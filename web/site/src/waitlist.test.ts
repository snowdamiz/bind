import { describe, expect, test } from "vitest";
import { parseWaitlist } from "./waitlist.ts";

describe("parseWaitlist", () => {
  test("an unset ID leaves the waitlist closed", () => {
    expect(parseWaitlist(undefined)).toEqual({ open: false });
  });

  test("a Formspree form ID opens it, posting to that form's endpoint", () => {
    expect(parseWaitlist("xyzAB12c")).toEqual({ open: true, action: "https://formspree.io/f/xyzAB12c" });
  });

  test.each(["", " xyzab12c", "xyzab12c\n", "https://formspree.io/f/xyzab12c", "f/xyzab12c", "xyz-ab12c", "xyz_ab12c", "xyz?a=b", "ab12c/../x", "äbc", "abc%2F"])(
    "%j is refused",
    (formId) => {
      expect(() => parseWaitlist(formId)).toThrow(/^PUBLIC_WAITLIST_FORM_ID must be only the letters and digits/);
    },
  );

  test("the error does not repeat the value, which may be a secret pasted by mistake", () => {
    const secret = "sk_live_51Hx9yQ2eZvKYlo2C";
    expect(() => parseWaitlist(secret)).toThrow(expect.objectContaining({ message: expect.not.stringContaining(secret) }));
  });
});
