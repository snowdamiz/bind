# 0. How the main loop works, in plain terms

This page explains when the agent wakes up, what it looks at, and how it decides what to put on a dashboard. It uses no terms from the rest of the plan without saying what they mean. Every number here is a starting value from sections 6, 8, 10 and 12, and each one gets tuned on real projects.

## The short version

- **No agent reads the logs on a timer.** Plain code handles every log line within seconds of its arrival. That code never calls a model.
- **Events wake the agent, not a clock.** A new kind of log line, a code push, a new field, or a question from you each start one small job.
- **The agent looks at shapes, not at lines.** A shape is one logging statement in your code, such as `order ... paid ... in ...ms`. A million lines of that shape are one shape. The agent sees it once, with the code that wrote it and five sample lines.
- **Dashboards are built from summaries.** The dashboard agent reads the list of event types, their fields, and statistics about them. It never reads log text.
- **A few jobs do run on a clock.** Alert rules are checked every minute, field statistics are refreshed once a day, and each dashboard gets a review once a week. Of these, only the weekly review can call a model.

## What happens to one log line

```mermaid
flowchart TD
  A["A log line arrives"] --> B{"Does plain code know this shape"}
  B -- "yes" --> C["Code pulls out the fields. No model."]
  C --> D["The line is searchable, and its event feeds dashboards"]
  B -- "no" --> E["The line is stored and searchable at once"]
  E --> F{"Seen 5 times, or seen twice and 60 seconds passed"}
  F -- "yes" --> G["The agent reads the code and 5 samples, once"]
  G --> H["A parser for this shape is published"]
  H --> I["Code handles every later line of this shape"]
  H --> J["Lines already stored are parsed again by code"]
  F -- "seen only once" --> K["Looked at once a day, in a batch"]
```

Two things make the "yes" branch the common one.

1. **The service reads your code before your logs.** When you connect a repo, it lists every logging statement in it. Those shapes are known before the first line arrives. No model is used for this step.
2. **A shape costs one model call, however many lines it has.** After the parser is published, plain code handles that shape. The target is that more than 99.9% of lines never involve a model.

## What wakes the agent

| What happens | How soon the agent acts | What it does | Uses a model |
| --- | --- | --- | --- |
| You connect a repo | At once | Lists every logging statement in the code. Then describes up to 200 of the most useful ones in advance, so their fields are ready when traffic starts. | No for the list. Yes for the 200. |
| You push code | On each push | Reads only the files that changed and updates its list of logging statements. | No |
| A pull request changes a logging statement | When the pull request opens or updates | Works out which fields, charts and alerts the change affects, and prepares the new parser so it is ready when the code ships. | Only when it cannot carry the fields over by itself, and for at most 10 statements per pull request |
| A log shape appears that has no parser | After 5 lines of it, or after 60 seconds if it has repeated at least once | Waits up to 30 seconds to group shapes from the same file, then reads the code and five samples and writes the parser. Up to 8 shapes share one call. | Yes, once |
| A shape was seen only once | Once a day | Handles all such rare shapes of a service in one batch. | Yes, once per batch |
| A parser is published | At once | Plain code parses the lines of that shape that are already stored, up to 30 days back. | No |
| The first typed events exist | When 3 event types have a parser and 200 events exist, or 10 minutes after the first event | Builds the first dashboard. | Yes, once |
| A new event type or a new meaningful field appears | 30 minutes after the last such change, and within 6 hours at most | Adds what the new data makes possible. | Yes, once |
| A chart depends on a field that went away | Within 5 minutes | Repairs or removes only the broken charts. | Yes, once |
| A week has passed | Once a week per project. Once a month if nobody opened the dashboard in 14 days. | Reviews the dashboard: adds a little, retires what is dead. | Only if something changes |
| You ask in chat, or click "Suggest items" | At once | Answers from queries it runs, or proposes items. | Yes |
| A minute has passed | Every minute | Checks alert rules against the latest numbers. | No |
| A day has passed | Once a day | Refreshes statistics about each field, such as how often it is empty and what range it covers. | No |

The waits are deliberate. Waiting for a line to repeat keeps a one-off line from costing a model call. Thirty minutes after a schema change lets a deploy that adds ten new log statements settle, so the dashboard changes once and not ten times.

## A new project, step by step

1. **You connect your repo.** The service lists your logging statements. The onboarding target for this step is two minutes, and it uses no model. It then prepares parsers for the most useful 200 in the background.
2. **You install the SDK and deploy.** The first log line shows in the log viewer within about 30 seconds.
3. **Lines start to match.** A line whose statement was prepared in step 1 gets its fields at once. The first lines of any other statement wait until the shape has repeated, as the table above says. The target for the parser is then about 2 minutes in the usual case and under 10 minutes in the slow case.
4. **The dashboard is still blank.** You can already search logs and watch shapes fill in.
5. **The first dashboard appears.** Once 3 event types have parsers and 200 events exist, or 10 minutes after the first event, the dashboard agent runs. It publishes within about 2 minutes. The first version has at most 4 pages and 24 items.
6. **From then on it grows in small steps.** Each later run adds a few items at the end of a page and never moves what is already there.

The target for the whole path, from sign-in to the first dashboard, is under 15 minutes.

## How it decides what to build

The dashboard agent is mostly plain code. A model does one part of the job.

1. **Code proposes.** A fixed catalog maps what a field means to charts that are known to be useful. A money field proposes revenue over time and average order value. A user ID that appears on several events in order proposes a funnel. A duration field proposes latency percentiles. Records at error level propose an error rate. Section 8 has the full catalog.
2. **Code scores.** Each proposal gets a score from six things: how much that kind of metric matters for this kind of app, how much data there is, how clean the data is, whether it is tied to a user or an account, whether the dashboard already shows something like it, and how you treated similar items before.
3. **A model arranges.** It sees the top 40 proposals and a short description of what your app does, taken from the README and the route list. It picks which ones to show, groups them into pages, and writes titles. It cannot write a query or invent a metric. It can only choose from the list.
4. **Every chosen item is run.** An item that returns no data, a flat line, or a copy of another item is dropped, and the next best proposal takes its place.
5. **The result is published with a changelog entry.** The entry says what was added and why, such as "order.paid carries a money field and fires 1,240 times per day". You can revert any entry.

If the model call fails, the agent still publishes a dashboard, laid out by score with default titles.

## What it does on later runs

| Run | May add | May retire | May rename | May move |
| --- | --- | --- | --- | --- |
| After a new event type or field | 3 items, 1 page | Nothing | Nothing | Nothing |
| After a broken field | Replacements in place | Only broken items it cannot repair | Nothing | Nothing |
| Weekly review | 4 items | 3 items | 3 items | Nothing |

An item is retired only if the agent made it, you never pinned or edited it, and it is at least 7 days old. It must also have shown no data for 14 days in a row, or had no views in 30 days on a page that was itself viewed.

## What keeps it from doing too much

- **One dashboard run at a time per project, and at most four automatic runs a day.**
- **It never touches your work.** An item you pinned, edited, built by hand or saved from chat is yours. A change to it becomes a suggestion you can accept or dismiss.
- **It remembers a no.** If you delete an item or revert a change, the agent does not propose that item again until you lift the block in settings.
- **It does not change a page while you are looking at it.** The page shows a notice, and the changes apply when you click.
- **It has a budget.** A paid project can have 100 new shapes plus 1 per GB described each month, and a free project 50, with a larger allowance in the first 30 days. Past the budget, new shapes still get fields with plain names from the code, and the model fills in meaning when the budget resets.
- **You can turn it down.** A project setting switches the dashboard agent between acting by itself, only suggesting, and off.

## An ordinary week

- **Monday.** You deploy a change that adds a log line for refunds. The push already told the service about the new statement. The first five refund lines arrive, and a parser follows in about two minutes. Thirty minutes later the dashboard agent adds a "Refunds per day" item to the Revenue page and writes a changelog entry.
- **Tuesday.** You ask in chat which accounts refund most. The chat agent runs a query, shows a table, and you save it to a page. That item is now yours, and the agent leaves it alone.
- **Wednesday.** A colleague opens a pull request that rewords a log line. The service prepares the matching parser before the merge. When the code ships, the reworded line lands in the same event as before, so no chart breaks.
- **Thursday.** The error rate rule, checked every minute, fires after a bad deploy. No model is involved.
- **Sunday.** The weekly review finds a chart that has shown no data for 14 days and retires it, with a changelog entry you can revert.

## Where the details are

| Topic | Section |
| --- | --- |
| How a line is matched to a shape, and the path from SDK to storage | 6 |
| How logging statements are found in code | 4 |
| How the agent writes a parser and how sure it has to be | 10 |
| The chart catalog, the score, and the rules that protect your edits | 8 |
| Chat | 9 |
| Alerts | 12 |
| Pull requests and code pushes | 11 |
| Budgets and what they cost | 16 |
