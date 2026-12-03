import { expect, test } from "vitest";
import { AREAS as SITE_AREAS } from "../../site/src/art/areas.ts";
import { AREAS } from "./areas.ts";

test("the landing page's product frames list the app's areas in its order, with its labels and icons", () => {
  expect(SITE_AREAS).toEqual(AREAS.map(({ slug, label, icon }) => ({ slug, label, icon })));
});
