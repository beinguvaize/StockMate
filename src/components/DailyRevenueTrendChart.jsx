import React, { useMemo} from 'react';
import { 
 BarChart, 
 Bar, 
 XAxis, 
 YAxis, 
 CartesianGrid, 
 Tooltip, 
 ResponsiveContainer 
} from 'recharts';
import { useTenant } from '../context/TenantContext';
import { todayISOInAppTZ, getAppLocale } from '../lib/utils';
import { last14Days } from '../lib/dashboardCharts';
import { Card, CardHeader } from './ui/card';

/**
 * DailyRevenueTrendChart
 * A stacked bar chart showing Daily Cash vs Credit sales over the last 14 days.
 * Drawn in the web redesign's card (Dashboard, "Last 14 days").
 *
 * `sales` is the list the Dashboard already holds. The chart used to mount its
 * own useSales AND usePeople -- eight more requests on every Dashboard open,
 * the second reading staff only for a helper nothing called.
 */
const DailyRevenueTrendChart = ({ sales = [], today = null, playing = false, emptyText = 'No sales in the last 14 days yet', className = '', style }) => {
 const { businessProfile } = useTenant();
 const currency = businessProfile?.currencySymbol || '₹';

 // Countable sales on the shop's business day, as the tiles (lib/dashboardCharts).
 const data = useMemo(() => last14Days(sales, today || todayISOInAppTZ()), [sales, today]);

 const hasData = useMemo(() => {
 return data.some(d => d.total > 0);
}, [data]);

 const formatYAxis = (value) => {
 if (value >= 1000) return `${currency}${(value / 1000).toFixed(1)}k`;
 return `${currency}${value}`;
};

 const CustomTooltip = ({ active, payload, label}) => {
 if (active && payload && payload.length) {
 const cash = payload.find(p => p.dataKey === 'cash')?.value || 0;
 const credit = payload.find(p => p.dataKey === 'credit')?.value || 0;
 return (
 <div className="rounded-[10px] bg-ink px-3 py-2 text-[12px] leading-snug text-white shadow-lg">
 <p className="text-white/70 mb-1">{label}</p>
 <p className="flex justify-between gap-5"><span className="flex items-center gap-1.5"><i className="size-2 rounded-[2px] bg-[#9AA0A8]" />Cash</span><span className="font-tight font-semibold tabular-nums">{currency}{cash.toLocaleString(getAppLocale())}</span></p>
 <p className="flex justify-between gap-5"><span className="flex items-center gap-1.5"><i className="size-2 rounded-[2px] bg-amber" />Credit</span><span className="font-tight font-semibold tabular-nums">{currency}{credit.toLocaleString(getAppLocale())}</span></p>
 <p className="flex justify-between gap-5 mt-1 pt-1 border-t border-white/15"><span>Total</span><span className="font-tight font-semibold tabular-nums">{currency}{(cash + credit).toLocaleString(getAppLocale())}</span></p>
 </div>
 );
}
 return null;
};

 // Web redesign: "Last 14 days", stacked bars, cash in ink, credit in amber.
 // Same days and the same cash / credit rule as before.
 return (
 <Card className={`flex flex-col ${className}`} style={style}>
 <CardHeader title="Last 14 days" aside={
 <>
 <span className="flex items-center gap-1.5 text-body"><i className="size-2.5 rounded-[3px] bg-ink-2" />Cash sales</span>
 <span className="flex items-center gap-1.5 text-body"><i className="size-2.5 rounded-[3px] bg-amber" />Credit sales</span>
 </>
 } />

 <div className="relative mt-3.5 h-[190px]">
 {!hasData ? (
 <div className="absolute inset-0 flex items-center justify-center text-[13px] text-mute">{emptyText}</div>
 ) : (
 <ResponsiveContainer width="100%" height="100%" debounce={50}>
 <BarChart data={data} margin={{ top: 6, right: 0, left: -14, bottom: 0}} barCategoryGap="22%">
 <CartesianGrid strokeDasharray="4 4" vertical={false} stroke="#F0EFED" />
 <XAxis dataKey="date" axisLine={false} tickLine={false} interval="preserveStartEnd"
 tick={{ fill: '#8A9099', fontSize: 11 }} tickFormatter={(v) => String(v).replace(/^\D+\s*/, '')} />
 <YAxis axisLine={false} tickLine={false} tick={{ fill: '#8A9099', fontSize: 11 }} tickFormatter={formatYAxis} width={52} />
 <Tooltip content={<CustomTooltip />} cursor={{ fill: 'rgba(17,20,24,0.03)'}} />
 <Bar dataKey="cash" stackId="a" fill="#2E343B" radius={[0, 0, 1, 1]} maxBarSize={22}
 isAnimationActive={playing} animationBegin={200} animationDuration={280} animationEasing="ease-out" />
 <Bar dataKey="credit" stackId="a" fill="#E8890C" radius={[3, 3, 0, 0]} maxBarSize={22}
 isAnimationActive={playing} animationBegin={200} animationDuration={280} animationEasing="ease-out" />
 </BarChart>
 </ResponsiveContainer>
 )}
 </div>
 </Card>
 );
};

export default DailyRevenueTrendChart;
