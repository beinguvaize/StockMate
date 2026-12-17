import React from 'react';
import { Lock } from 'lucide-react';
import { usePlanLock } from '../../context/PlanLockContext';

/**
 * The lock badge (mockup subscription-lock): one size, always the top-right
 * corner of the action it sits on. The action needs `relative` positioning
 * (or use <Lockable>). Renders nothing while the shop is not locked.
 * Screen readers hear "locked, plan ended" with the action's own name.
 */
export default function LockBadge({ className = '' }) {
  const { locked } = usePlanLock();
  if (!locked) return null;
  return (
    <span className={`lkb ${className}`}>
      <Lock aria-hidden="true" />
      <span className="sr-only">, locked: plan ended</span>
    </span>
  );
}

/**
 * Wrap any clickable action: while locked, the click opens the renew poster
 * and the action does not run; the badge shows in the corner. Not locked:
 * the child renders exactly as it was (no wrapper element at all).
 *
 *   <Lockable><Button onClick={openAdd}>Add product</Button></Lockable>
 */
export function Lockable({ children, handler = 'onClick' }) {
  const { locked, guard } = usePlanLock();
  if (!locked || !React.isValidElement(children)) return children;
  const original = children.props[handler];
  return (
    <span className="relative inline-flex">
      {React.cloneElement(children, { [handler]: guard(original) })}
      <LockBadge />
    </span>
  );
}
