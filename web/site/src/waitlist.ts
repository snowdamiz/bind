export const WAITLIST_HREF = "/#waitlist";

export const FORMSPREE = "https://formspree.io";

export type Waitlist = { readonly open: true; readonly action: string } | { readonly open: false };

// formId is PUBLIC_WAITLIST_FORM_ID, the public ID at the end of a Formspree form's endpoint.
// Unset, the site says the waitlist opens soon and has no form.
export function parseWaitlist(formId: string | undefined): Waitlist {
  if (formId === undefined) return { open: false };
  if (!/^[A-Za-z0-9]+$/.test(formId)) {
    throw new Error(
      `PUBLIC_WAITLIST_FORM_ID must be only the letters and digits after /f/ in the form's endpoint, ${FORMSPREE}/f/<id>, or unset. The value is not repeated here, in case a secret was pasted by mistake.`,
    );
  }
  return { open: true, action: `${FORMSPREE}/f/${formId}` };
}
