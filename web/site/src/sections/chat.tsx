import { Icon } from "#design";
import sparkles from "lucide-static/icons/sparkles.svg?raw";
import bookmark from "lucide-static/icons/bookmark.svg?raw";
import database from "lucide-static/icons/database.svg?raw";
import bell from "lucide-static/icons/bell-ring.svg?raw";
import message from "lucide-static/icons/message-square.svg?raw";
import send from "lucide-static/icons/send.svg?raw";
import { areaPath, linePath, pointX } from "../art/chart.ts";
import { Frame, Panel } from "../art/frame.tsx";
import { Slot } from "../art/template.tsx";
import { CHAT, MS, ORDER_PAID, SLOW_ALERT, SLOWDOWN } from "../sample.ts";
import { Section } from "./section.tsx";
import art from "./art.module.css";
import styles from "./chat.module.css";

const BOX = { w: 520, h: 150, pad: 4 };
const MARK_X = pointX(SLOWDOWN.released, SLOWDOWN.p95.length, BOX);
const QUERY = `p95(${MS.name})`;
// A value keeps its unit on its line.
const ms = (value: number) => `${value}\u00a0ms`;
const ANSWER = `rose from ${ms(SLOWDOWN.before)} to ${ms(SLOWDOWN.now)} at ${SLOWDOWN.at}, the minute release ${SLOWDOWN.release} went out.`;
const ALERT = `${QUERY} is ${ms(SLOWDOWN.now)}, above ${ms(SLOW_ALERT.above)} for ${SLOW_ALERT.minutes} minutes.`;

export function Chat() {
  return (
    <Section
      id="chat"
      split
      eyebrow="Chat and alerts"
      title="Ask in plain words."
      lede="Chat runs queries to answer you, and you can save any answer to a page. Alerts check the latest numbers every minute, without a model."
    >
      <div class={styles.stage}>
        <p class="sr-only">
          Chat answers the question why checkout got slower with a chart of {QUERY} for {ORDER_PAID.event}, which {ANSWER} It
          lists the {CHAT.queries.length} queries it ran and offers to save the answer to a page. A Slack alert reports that {ALERT}
        </p>
        <Frame path="chat" narrow class={styles.frame}>
          <Panel area="chat">
            <p class={styles.ask}>{CHAT.question}</p>
            <div class={styles.answer}>
              <span class={styles.avatar}>
                <Icon svg={sparkles} />
              </span>
              <div class={styles.answerBody}>
                <p>
                  <code>
                    <Slot field={MS}>{QUERY}</Slot>
                  </code>{" "}
                  for <code>{ORDER_PAID.event}</code> {ANSWER}
                </p>
                <div class={styles.chart}>
                  <p class={styles.chartHead}>
                    <span>
                      {QUERY}, {ORDER_PAID.event}
                    </span>
                    <b>{SLOWDOWN.now} ms</b>
                  </p>
                  <svg viewBox={`0 0 ${BOX.w} ${BOX.h}`} preserveAspectRatio="none" class={art.amber}>
                    {[0.25, 0.5, 0.75].map((t) => (
                      <line class={styles.grid} x1="0" x2={BOX.w} y1={BOX.h * t} y2={BOX.h * t} />
                    ))}
                    <path class={styles.area} d={areaPath(SLOWDOWN.p95, BOX, 300)} />
                    <path class={styles.stroke} d={linePath(SLOWDOWN.p95, BOX, 300)} />
                    <line class={styles.release} x1={MARK_X} x2={MARK_X} y1="0" y2={BOX.h} />
                  </svg>
                  <p class={styles.axis}>
                    <span>{SLOWDOWN.from}</span>
                    <span class={styles.tag}>{SLOWDOWN.release}</span>
                    <span>{SLOWDOWN.to}</span>
                  </p>
                </div>
                <div class={styles.queries}>
                  <p class={styles.qHead}>
                    <Icon svg={database} />
                    Ran {CHAT.queries.length} queries
                  </p>
                  {CHAT.queries.map((query) => (
                    <code>{query}</code>
                  ))}
                </div>
                <p class={styles.actions}>
                  <span class={styles.save}>
                    <Icon svg={bookmark} />
                    Save to page
                  </span>
                  <span class={styles.ghost}>Open in Logs</span>
                </p>
              </div>
            </div>
            <p class={styles.compose}>
              Ask about your events
              <Icon svg={send} />
            </p>
          </Panel>
        </Frame>
        <div class={[art.card, styles.alert]} data-mock="" aria-hidden="true">
          <p class={art.cardHead}>
            <Icon svg={message} />
            Slack <span class={styles.channel}>{SLOW_ALERT.channel}</span>
          </p>
          <div class={styles.alertBody}>
            <span class={styles.bell}>
              <Icon svg={bell} />
            </span>
            <div>
              <p class={styles.alertTitle}>{SLOW_ALERT.name}</p>
              <p class={styles.alertText}>{ALERT}</p>
            </div>
          </div>
          <p class={styles.alertFoot}>Checked every minute</p>
        </div>
      </div>
    </Section>
  );
}
