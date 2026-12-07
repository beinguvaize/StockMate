import { describe, it, expect } from 'vitest';
import { returnClientOf } from './returnClient';

const clients = [{ id: 'c1', name: 'Shop One' }, { id: 'c2', name: 'Gone', deleted_at: '2026-01-01' }];

describe('returnClientOf', () => {
  it('reads the client from shopId, where sales file it', () => {
    expect(returnClientOf({ id: 's1', shopId: 'c1' }, clients)).toEqual({ id: 'c1', name: 'Shop One' });
  });
  it('falls back to customerInfo.id when the sale has no shopId', () => {
    expect(returnClientOf({ id: 's1', customerInfo: { id: 'c1', name: 'x' } }, clients)).toEqual({ id: 'c1', name: 'Shop One' });
  });
  it('a walk-in sale gives a walk-in return', () => {
    expect(returnClientOf({ id: 's1' }, clients)).toEqual({ id: null, name: null });
    expect(returnClientOf({ id: 's1', shopId: null, customerInfo: { name: 'Walk-in' } }, clients)).toEqual({ id: null, name: null });
  });
  it('an id that is not a client of the shop is not credited to anyone', () => {
    expect(returnClientOf({ id: 's1', shopId: 'route-9' }, clients)).toEqual({ id: null, name: null });
    expect(returnClientOf({ id: 's1', shopId: 'c2' }, clients)).toEqual({ id: null, name: null });
  });
  it('keeps the bill\'s id when the client list has not loaded', () => {
    expect(returnClientOf({ id: 's1', shopId: 'c1', customerInfo: { name: 'Shop One' } }, undefined)).toEqual({ id: 'c1', name: 'Shop One' });
  });
  it('no sale, no client', () => {
    expect(returnClientOf(null, clients)).toEqual({ id: null, name: null });
  });
});
