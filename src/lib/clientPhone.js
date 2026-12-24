/**
 * A client's phone number. `phone` holds it; `contact` is the contact
 * person's name, and is used only when it is plainly a number (old rows).
 */
export const clientPhone = (client) => {
  if (client?.phone) return client.phone;
  const contact = String(client?.contact || '');
  return contact.replace(/\D/g, '').length >= 10 ? contact : '';
};
