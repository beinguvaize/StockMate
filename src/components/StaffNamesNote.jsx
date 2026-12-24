import React from 'react';
import { Button } from './ui/button';

/** In place of an empty staff list whose read failed: says so, and tries again. */
export default function StaffNamesNote({ onRetry, className = '' }) {
  return (
    <div role="alert" className={`flex flex-wrap items-center gap-3 rounded-xl bg-bad-soft px-3 py-2.5 text-[12.5px] text-bad-text ${className}`}>
      <span className="min-w-0 flex-1">Staff names could not be read. Check the internet, then try again.</span>
      <Button type="button" variant="outline" size="sm" onClick={() => onRetry?.()}>Try again</Button>
    </div>
  );
}
