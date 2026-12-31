import { describe, it, expect } from 'vitest';
import { canManageUsers, canTouchLogin, isOwnerLogin } from './userPermissions';
import { userRowActions, templatesFor, seatsFull } from './usersView';

const owner = { id: 'o', roles: ['OWNER'], status: 'ACTIVE' };
const staff = { id: 's', roles: ['STAFF'], status: 'ACTIVE', permissions: { sales: { view: true, edit: true } } };
const customWith = { id: 'c1', roles: ['CUSTOM'], status: 'ACTIVE', permissions: { users: { view: true, edit: true } } };
const customViewOnly = { id: 'c2', roles: ['CUSTOM'], status: 'ACTIVE', permissions: { users: { view: true, edit: false } } };
const customWithout = { id: 'c3', roles: ['CUSTOM'], status: 'ACTIVE', permissions: { sales: { view: true, edit: true } } };

describe('canManageUsers: one rule for the Users page', () => {
  it('owner: opens and changes', () => {
    expect(canManageUsers(owner, 'view')).toBe(true);
    expect(canManageUsers(owner, 'edit')).toBe(true);
    expect(canManageUsers({ roles: ['GLOBAL_ADMIN'] })).toBe(true);
  });
  it('staff without Users: refused, though STAFF views every other module', () => {
    expect(canManageUsers(staff, 'view')).toBe(false);
    expect(canManageUsers(staff, 'edit')).toBe(false);
  });
  it('staff with Users switched on: allowed (the switch decides, not the template)', () => {
    expect(canManageUsers({ ...staff, permissions: { users: { view: true, edit: true } } })).toBe(true);
  });
  it('custom with Users: opens and changes', () => {
    expect(canManageUsers(customWith, 'view')).toBe(true);
    expect(canManageUsers(customWith, 'edit')).toBe(true);
  });
  it('custom with Users view only: opens, no buttons', () => {
    expect(canManageUsers(customViewOnly, 'view')).toBe(true);
    expect(canManageUsers(customViewOnly, 'edit')).toBe(false);
  });
  it('custom without Users: refused', () => {
    expect(canManageUsers(customWithout, 'view')).toBe(false);
    expect(canManageUsers(customWithout, 'edit')).toBe(false);
  });
  it('nobody, an inactive or a removed login: refused', () => {
    expect(canManageUsers(null)).toBe(false);
    expect(canManageUsers({ ...customWith, status: 'INACTIVE' })).toBe(false);
    expect(canManageUsers({ ...customWith, deleted_at: '2026-11-01' })).toBe(false);
  });
  it('a non-owner never manages an owner, nor hands out Owner', () => {
    expect(isOwnerLogin(owner)).toBe(true);
    expect(canTouchLogin(owner, customWith)).toBe(false);
    expect(canTouchLogin(staff, customWith)).toBe(true);
    expect(canTouchLogin(owner, owner)).toBe(true);
    expect(templatesFor(customWith).map((t) => t.id)).not.toContain('OWNER');
    expect(templatesFor(owner).map((t) => t.id)).toContain('OWNER');
  });
});

describe('row buttons follow the permission', () => {
  const row = { id: 'x', roles: ['SALES'], status: 'ACTIVE' };
  it('owner and custom-with see them; staff and custom-without do not', () => {
    expect(userRowActions(row, owner).canEdit).toBe(true);
    expect(userRowActions(row, customWith)).toMatchObject({ canEdit: true, canToggle: true, canRemove: true });
    expect(userRowActions(row, staff)).toMatchObject({ canManage: false, canEdit: false, canToggle: false, canRemove: false });
    expect(userRowActions(row, customWithout).canManage).toBe(false);
    expect(userRowActions(row, customViewOnly).canManage).toBe(false);
  });
  it('custom-with cannot manage the owner row', () => {
    expect(userRowActions(owner, customWith).canManage).toBe(false);
  });
});

describe('seat limit from PLANS', () => {
  const active = (n) => Array.from({ length: n }, (_, i) => ({ id: `u${i}`, status: 'ACTIVE' }));
  it('full at maxUsers, inactive logins do not count, unlimited never full', () => {
    expect(seatsFull(active(3), 'PRO')).toBe(true);
    expect(seatsFull(active(2), 'PRO')).toBe(false);
    expect(seatsFull([...active(2), { id: 'z', status: 'INACTIVE' }], 'PRO')).toBe(false);
    expect(seatsFull(active(1), 'GROWTH')).toBe(true);
    expect(seatsFull(active(1), 'FREE')).toBe(true);
    expect(seatsFull(active(50), 'ENTERPRISE')).toBe(false);
    expect(seatsFull(active(50), 'NOPE')).toBe(false);
  });
});
