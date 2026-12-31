import React, { useCallback } from 'react';
import { Lock } from 'lucide-react';
import { useTenant } from '../../context/TenantContext';
import { usePayroll } from '../../hooks/usePayroll';
import { useAccounts, accountForMethod } from '../../hooks/useAccounts';
import { useOnline } from '../../hooks/useNeedsInternet';
import PayHistory from '../../components/payroll/PayHistory';
import { NeedsInternetPage } from '../../components/ui/NeedsInternet';
import { WORDS, readState, unavailable } from '../../lib/needsInternet';

/**
 * /payroll for a shop whose plan no longer includes Payroll (Director,
 * 17 Dec): past pay runs and payslips stay readable and printable. No new
 * runs, no edits, no deletes, no staff changes: nothing here writes.
 */
export default function PayHistoryOnly() {
  const { currentTenantId, businessProfile } = useTenant();
  const { accounts = [] } = useAccounts(currentTenantId);
  const { employees, payrollRecords, payrollPaymentMethods, recordsError, recordsLoading, refetch } = usePayroll(currentTenantId);
  const online = useOnline();
  const records = readState({ error: recordsError, loading: recordsLoading, online });
  const missing = unavailable(records) || records === 'getting';
  const accountFor = useCallback((method) => accounts.find((a) => a.id === accountForMethod(accounts, method))?.name || null, [accounts]);

  return (
    <div className="flex flex-col pb-16" data-testid="pay-history-only">
      <div className="m-rise mb-4 flex items-start gap-3 rounded-[14px] border border-line bg-surface px-4 py-3.5">
        <span className="grid h-9 w-9 shrink-0 place-items-center rounded-full bg-well text-ink-2" aria-hidden="true"><Lock size={16} /></span>
        <span className="min-w-0">
          <b className="block font-tight text-[14.5px] font-semibold text-ink">Payroll is on the Pro plan</b>
          <small className="block text-[12.5px] text-mute">Past pay runs and payslips stay here to read and print. New pay runs and changes need Pro.</small>
        </span>
      </div>
      {missing ? (
        <NeedsInternetPage state={records} error={recordsError} onRetry={refetch}
          words={{ offlineTitle: WORDS.pay.historyTitle, offlineText: WORDS.pay.historyText, failedTitle: WORDS.pay.historyFailedTitle, failedText: WORDS.pay.historyFailedText }} />
      ) : (
        <PayHistory readOnly records={payrollRecords} methods={payrollPaymentMethods} accountFor={accountFor} accounts={accounts}
          employees={employees} business={businessProfile} />
      )}
    </div>
  );
}
