import React from 'react';
import { cn } from '../../../../lib/utils';

/**
 * A key hint printed beside its control ("F10", "Esc", "Ctrl P"). On a dark or
 * amber button it turns translucent white. Hidden from screen readers: the
 * control's own name says what it does; aria-keyshortcuts says the key.
 */
export default function Kbd({ children, onDark = false, className }) {
  return (
    <kbd aria-hidden="true"
      className={cn('ml-1.5 inline-block rounded-[5px] px-[5px] font-tight text-[10.5px] font-semibold leading-[1.5] align-middle not-italic',
        onDark ? 'bg-white/20 text-white' : 'bg-surface text-body shadow-[0_0_0_1px_rgba(17,20,24,0.12),0_1px_0_rgba(17,20,24,0.08)]',
        className)}>
      {children}
    </kbd>
  );
}
