// What is taken out of a request before it leaves for a partner site. A fixed
// pattern, not a judgment:
// - an email address: letters, digits and . _ % + - before an @, then a domain with a dot;
// - a phone number: 7 to 15 digits, with spaces, dots, dashes or brackets between
//   them and an optional + in front, except a date written like 2026-12-04.

const EMAIL = /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g;
const PHONE = /\+?\(?\d[\d\s().-]{5,}\d/g;
const DATES = /(\b\d{4}-\d{2}-\d{2}\b)/;

export const EMAIL_MARK = "[email removed]";
export const PHONE_MARK = "[phone removed]";

/**
 * Replace email addresses and phone numbers in a request.
 *
 * @param {string} text
 * @return {{text: string, emails: number, phones: number}}
 */
export function removePrivate(text) {
  let emails = 0;
  let phones = 0;
  let out = String(text).replace(EMAIL, () => {
    emails += 1;
    return EMAIL_MARK;
  });
  // Dates are set apart first, so "2026-12-04 10" is a date and a number.
  out = out.split(DATES).map((part, i) => (i % 2 === 1 ? part : part.replace(PHONE, (match) => {
    const digits = match.replace(/\D/g, "").length;
    if (digits < 7 || digits > 15) return match;
    phones += 1;
    return PHONE_MARK;
  }))).join("");
  return { text: out, emails, phones };
}

/**
 * What was removed, in words for the log and the receipt; "" when nothing was.
 *
 * @param {{emails: number, phones: number}} counts
 * @return {string}
 */
export function describeRemoved({ emails, phones }) {
  const parts = [];
  if (emails) parts.push(`${emails} email address${emails === 1 ? "" : "es"}`);
  if (phones) parts.push(`${phones} phone number${phones === 1 ? "" : "s"}`);
  return parts.join(", ");
}
