import { Errored, Loading } from "solid-js";
import { render } from "@solidjs/web";
import { FailureScreen, Splash } from "./pages/failure.tsx";
import { Router } from "./router.tsx";
import { SessionProvider } from "./session/session.tsx";
import "./styles/tokens.css";
import "./styles/base.css";

const root = document.getElementById("app");
if (!root) throw new Error("index.html has no #app element");

render(
  () => (
    <Router>
      {(props) => (
        <Errored fallback={(error, reset) => <FailureScreen error={error()} onRetry={reset} />}>
          <Loading fallback={<Splash />}>
            <SessionProvider>{props.children}</SessionProvider>
          </Loading>
        </Errored>
      )}
    </Router>
  ),
  root,
);
