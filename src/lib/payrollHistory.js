/** The payroll page itself (not an employee sub-page), with or without the legacy shop slug. */
export const payrollHistoryPath = (pathname, tenantSlug) => {
  const segs = String(pathname || '').split('/').filter(Boolean);
  const rest = tenantSlug ? segs.slice(1) : segs;
  return rest.length === 1 && rest[0] === 'payroll';
};
