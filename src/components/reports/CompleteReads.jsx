import React, { useCallback, useState } from 'react';
import { ReportReads } from './reportReads';

/**
 * Wraps a report. While any of its reads is short the report is hidden (it
 * stays mounted, so it can be read again) and only the notice is shown: never
 * a total worked out from part of the rows.
 */
export default function CompleteReads({ children }) {
  const [short, setShort] = useState({});
  const tell = useCallback((key, value) => setShort((prev) => {
    if (!value && !(key in prev)) return prev;
    const next = { ...prev };
    if (value) next[key] = value; else delete next[key];
    return next;
  }), []);
  const list = Object.values(short);
  return (
    <ReportReads.Provider value={tell}>
      {list.length > 0 && (
        <div role="alert" className="my-4 rounded-card border border-line bg-tile p-4 text-[13px] text-ink">
          {[...new Set(list.map((s) => s.problem))].map((p) => <p key={p} className="font-semibold">{p}</p>)}
          <p className="mt-1 text-ink-2">Its totals are not shown, because they would be too low.</p>
          <button type="button" className="mt-3 font-semibold underline" onClick={() => list.forEach((s) => s.retry())}>Try again</button>
        </div>
      )}
      <div hidden={list.length > 0}>{children}</div>
    </ReportReads.Provider>
  );
}
