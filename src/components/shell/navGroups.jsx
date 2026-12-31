import React from 'react';
import { LayoutDashboard, Package, Truck, BarChart3, Banknote, ShoppingCart, Wallet, Users as UsersIcon, Settings as SettingsIcon, BookOpen, ShoppingBag, FileText, ScrollText, Factory, CalendarClock, ScanBarcode, Landmark, ChefHat, FilePen, Car, Monitor } from 'lucide-react';

// ── Side menu groups ─────────────────────────────────────────────────────
// The redesign groups the menu as the phone drawer does. The items, their
// paths, permission keys and module toggles are exactly the ones the menu
// had before; only their order and headings changed. `key` is for lookups
// (the "New sale" button reads the Sales item's gates); `admin` marks the
// two items the phone header's account menu also lists.
export const buildNavGroups = ({ navItem, t, isOwner, basePath, ICON, showTillBills = false }) => {
  const k = (key, item, extra = {}) => ({ ...item, key, ...extra });
  return [
    { key: 'main', label: null, items: [
      k('dashboard', navItem('Dashboard', '/dashboard', <LayoutDashboard size={ICON} />, 'dashboard')),
      k('sales', navItem('Sales', '/sales', <ShoppingCart size={ICON} />, 'sales')),
      // Bills from the desktop till that need the owner (refused or flagged).
      // Only for a login that may review them, in a shop that has a till
      // (useNavModel decides); every other shop never sees the row.
      k('till-bills', navItem('Till bills', '/sales/till-bills', <Monitor size={ICON} />, 'sales', null, !showTillBills), { sub: true }),
      k('invoices', navItem('Invoices', '/invoices', <FileText size={ICON} />, 'sales')),
      k('inventory', navItem(t('inventory'), '/inventory', <Package size={ICON} />, 'inventory', 'inventory')),
      k('purchases', navItem('Purchases', '/purchases', <ShoppingBag size={ICON} />, 'purchases')),
    ] },
    { key: 'money', label: 'Money', items: [
      k('expenses', navItem('Expenses', '/expenses', <Wallet size={ICON} />, 'expenses')),
      k('daybook', navItem('Day Book', '/daybook', <BookOpen size={ICON} />, 'daybook')),
      k('accounts', navItem('Cash & Bank', '/accounts', <Landmark size={ICON} />, 'daybook')),
    ] },
    { key: 'people', label: 'People', items: [
      k('clients', navItem('Clients', '/clients', <UsersIcon size={ICON} />, 'clients')),
      k('suppliers', navItem('Suppliers', '/suppliers', <Truck size={ICON} />, 'suppliers')),
      k('payroll', navItem('Payroll', '/payroll', <Banknote size={ICON} />, 'payroll', 'payroll')),
    ] },
    { key: 'more', label: 'More', items: [
      k('estimates', navItem('Estimates', '/estimates', <FilePen size={ICON} />, 'sales')),
      k('manufacturing', navItem('Manufacturing', '/manufacturing', <Factory size={ICON} />, 'inventory', 'manufacturing')),
      k('kds', navItem('Kitchen', '/kds', <ChefHat size={ICON} />, 'sales', 'kot')),
      k('appointments', navItem('Appointments', '/appointments', <CalendarClock size={ICON} />, 'sales', 'appointments')),
      k('vehicles', navItem('Vehicles', '/vehicles', <Car size={ICON} />, 'vehicles', 'vehicles')),
      k('reports', navItem('Reports', '/reports', <BarChart3 size={ICON} />, 'reports')),
      k('labels', navItem('Labels', '/labels', <ScanBarcode size={ICON} />, 'inventory')),
      // Users management lives inside Settings -> Users & roles (single home)
      k('settings', navItem('Settings', '/settings', <SettingsIcon size={ICON} />, 'settings'), { admin: true }),
      ...(isOwner ? [{ key: 'audit-log', admin: true, label: 'Audit Log', path: `${basePath}/audit-log`, icon: <ScrollText size={ICON} />, hidden: false, locked: false }] : []),
    ] },
  ];
};
