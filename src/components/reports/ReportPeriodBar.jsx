import React, { useMemo, useState } from 'react';
import { useLinkedRange } from '../../lib/linkedRange';
import { Seg, DateField } from './frame';
import { buildGstPresets } from '../../lib/gstPeriod';

// Shared report period selector — preset pills (This Month / Last Month /
// This FY / This Year / All Time) + a from/to date range. Lifted from the
// P&L report so GST reports share the same theme + period scoping.
// Indian financial year runs Apr 1 → Mar 31.
//
// The presets are the shop's own days (lib/gstPeriod). They used to be built
// with toISOString(), which in India put "This Month" a day early at the start
// and a day short at the end.
export const buildReportPresets = () => buildGstPresets();

// Hook: holds the active preset + {from,to} range. Defaults to the given
// preset (This Month suits GST monthly returns).
export const useReportPeriod = (defaultPreset = 'THIS_MONTH') => {
  const presets = useMemo(buildReportPresets, []);
  // A link that names its period wins over the default preset.
  const linked = useLinkedRange();
  const [preset, setPreset] = useState(linked ? '' : defaultPreset);
  const [range, setRange] = useState(() => {
    if (linked) return { from: linked.from, to: linked.to };
    const p = presets.find((x) => x.id === defaultPreset) || presets[0];
    return { from: p.from, to: p.to };
  });
  const applyPreset = (id) => {
    const p = presets.find((x) => x.id === id);
    if (!p) return;
    setPreset(id);
    setRange({ from: p.from, to: p.to });
  };
  return { presets, preset, setPreset, range, setRange, applyPreset };
};

// Drawn as on reports-19 to 28: preset pills left, from → to dates right.
const ReportPeriodBar = ({ presets, preset, range, setRange, setPreset, applyPreset }) => (
  <div className="no-print mb-3.5 flex flex-wrap items-center gap-2.5">
    <Seg ariaLabel="Period" value={preset} onChange={applyPreset}
      items={presets.map((pr) => ({ id: pr.id, label: pr.label }))} />
    <div className="ml-auto flex items-center gap-2">
      <DateField label="From" value={range.from} onChange={(v) => { setPreset(''); setRange((r) => ({ ...r, from: v })); }} />
      <span className="text-[13px] text-mute">→</span>
      <DateField label="To" value={range.to} onChange={(v) => { setPreset(''); setRange((r) => ({ ...r, to: v })); }} />
    </div>
  </div>
);

export default ReportPeriodBar;
