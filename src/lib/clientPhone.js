/**
 * One phone number: digits and the marks people put between them, 10 to 13
 * digits in all. An address or two numbers together are not one.
 */
export const isOnePhone = (value) => {
  const s = String(value ?? '').trim();
  const digits = s.replace(/\D/g, '').length;
  return /^\+?[\d\s().-]+$/.test(s) && digits >= 10 && digits <= 13;
};

/**
 * A client's phone number. `phone` holds it; `contact` is the contact
 * person's name, and is used only when it is plainly a number (old rows).
 */
export const clientPhone = (client) => {
  if (client?.phone) return client.phone;
  return isOnePhone(client?.contact) ? String(client.contact) : '';
};
