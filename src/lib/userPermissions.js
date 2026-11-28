/**
 * Who may manage logins (Users & roles). One rule, used by the route guard,
 * the Settings rail, the Users page and its buttons.
 *
 *   - the owner (or a platform admin) always may;
 *   - any other login may only when its own permissions switch Users on:
 *     `users.view` opens the page, `users.edit` shows the buttons.
 *
 * The role template does not decide this. STAFF used to pass because
 * hasPermission('MANAGE_USERS') fell into STAFF's "view everything" branch,
 * while a Custom login with Users switched on was refused because no
 * permissions object has a MANAGE_USERS key.
 *
 * The server applies the same rule: public.can_manage_users() (users.edit)
 * in the users table policies and in the dynamic-service edge function.
 * A login that is not the owner cannot create, edit or remove an owner.
 */

const ADMIN_ROLES = ['OWNER', 'GLOBAL_ADMIN'];

export const isOwnerLogin = (user) => {
  const roles = user?.roles || [];
  return ADMIN_ROLES.some((r) => roles.includes(r));
};

/**
 * @param {object|null} user  the signed-in profile (users row)
 * @param {'view'|'edit'} action  'view' to open the page, 'edit' to change logins
 */
export function canManageUsers(user, action = 'edit') {
  if (!user) return false;
  if (user.deleted_at) return false;
  if (isOwnerLogin(user)) return true;
  if (user.status && user.status !== 'ACTIVE') return false;
  const mod = user.permissions?.users;
  if (!mod || typeof mod !== 'object') return false;
  // Edit implies view, as the permission switches already enforce.
  if (action === 'view') return mod.view === true || mod.edit === true;
  return mod.edit === true;
}

/** A login that is not the owner may not create, change or remove an owner. */
export function canTouchLogin(target, me) {
  if (isOwnerLogin(me)) return true;
  return !isOwnerLogin(target);
}
