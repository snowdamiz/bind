import { createSignal, Show } from "solid-js";
import { render } from "@solidjs/web";
import { Chart } from "../src/dashboard/charts/chart";
import "../src/styles/tokens.css";
import "../src/styles/base.css";
import "./charts.css";

function Fixture() {
  const [narrow, setNarrow] = createSignal(false);
  const [visible, setVisible] = createSignal(true);
  const [value, setValue] = createSignal(1200);
  return (
    <>
      <button onClick={() => setNarrow(!narrow())}>Resize</button>
      <button onClick={() => setVisible(!visible())}>Toggle charts</button>
      <button onClick={() => setValue(2400)}>Update data</button>
      <section class={narrow() ? "charts narrow" : "charts"} aria-label="Chart examples">
        <Show when={visible()}>
          <Chart label="Daily revenue" description={`Monday to Friday revenue rises from 400 to ${value().toLocaleString("en-US")} dollars.`} format="currency_usd"
            option={{
              grid: { left: 85, right: 24, top: 38, bottom: 35 },
              legend: { top: 6 },
              xAxis: { type: "category", data: ["Mon", "Tue", "Wed", "Thu", "Fri"] },
              yAxis: { type: "value" },
              tooltip: { trigger: "axis" },
              series: [{ name: "Revenue", type: "line", data: [400, 650, 600, 900, value()] }],
            }} />
          <Chart label="Request latency" description="Three endpoints, with checkout having the highest latency." format="duration_ms"
            option={{
              grid: { left: 85, right: 24, top: 38, bottom: 35 },
              legend: { top: 6 },
              xAxis: { type: "category", data: ["Search", "Account", "Checkout"] },
              yAxis: { type: "value" },
              tooltip: { trigger: "axis" },
              series: [{ name: "p95 latency", type: "bar", data: [120, 240, 560] }],
            }} />
        </Show>
      </section>
    </>
  );
}

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing chart fixture root");
render(() => <Fixture />, root);
