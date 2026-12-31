/* tslint:disable */
/* eslint-disable */

/**
 * `bill_totals(json) -> json`. See the crate notes for both shapes.
 */
export function bill_totals(input: string): string;

/**
 * `customer_statement(json) -> json`. See [`customer_statement_json`].
 */
export function customer_statement(input: string): string;

/**
 * `day_book(json) -> json`. See [`day_book_json`].
 */
export function day_book(input: string): string;

/**
 * `estimate_totals(json) -> json`. See [`estimate_totals_json`].
 */
export function estimate_totals(input: string): string;

/**
 * `gstr1(json) -> json`. See [`gstr1_json`].
 */
export function gstr1(input: string): string;

/**
 * `gstr3b(json) -> json`. See [`gstr3b_json`].
 */
export function gstr3b(input: string): string;

/**
 * `loan_figures(json) -> json`. See [`loan_figures_json`].
 */
export function loan_figures(input: string): string;

/**
 * `pay_run(json) -> json`. See [`pay_run_json`].
 */
export function pay_run(input: string): string;

/**
 * `purchase_totals(json) -> json`. See [`purchase_totals_json`].
 */
export function purchase_totals(input: string): string;

/**
 * `receivable_ageing(json) -> json`. See [`receivable_ageing_json`].
 */
export function receivable_ageing(input: string): string;

/**
 * `return_totals(json) -> json`. See [`return_totals_json`].
 */
export function return_totals(input: string): string;

/**
 * `supplier_statement(json) -> json`. See [`supplier_statement_json`].
 */
export function supplier_statement(input: string): string;

export type InitInput = RequestInfo | URL | Response | BufferSource | WebAssembly.Module;

export interface InitOutput {
    readonly memory: WebAssembly.Memory;
    readonly bill_totals: (a: number, b: number, c: number) => void;
    readonly customer_statement: (a: number, b: number, c: number) => void;
    readonly day_book: (a: number, b: number, c: number) => void;
    readonly estimate_totals: (a: number, b: number, c: number) => void;
    readonly gstr1: (a: number, b: number, c: number) => void;
    readonly gstr3b: (a: number, b: number, c: number) => void;
    readonly loan_figures: (a: number, b: number, c: number) => void;
    readonly pay_run: (a: number, b: number, c: number) => void;
    readonly purchase_totals: (a: number, b: number, c: number) => void;
    readonly receivable_ageing: (a: number, b: number, c: number) => void;
    readonly return_totals: (a: number, b: number, c: number) => void;
    readonly supplier_statement: (a: number, b: number, c: number) => void;
    readonly __wbindgen_externrefs: WebAssembly.Table;
    readonly __wbindgen_add_to_stack_pointer: (a: number) => number;
    readonly __wbindgen_export: (a: number, b: number) => number;
    readonly __wbindgen_export2: (a: number, b: number, c: number, d: number) => number;
    readonly __wbindgen_export3: (a: number, b: number, c: number) => void;
    readonly __wbindgen_start: () => void;
}

export type SyncInitInput = BufferSource | WebAssembly.Module;

/**
 * Instantiates the given `module`, which can either be bytes or
 * a precompiled `WebAssembly.Module`.
 *
 * @param {{ module: SyncInitInput }} module - Passing `SyncInitInput` directly is deprecated.
 *
 * @returns {InitOutput}
 */
export function initSync(module: { module: SyncInitInput } | SyncInitInput): InitOutput;

/**
 * If `module_or_path` is {RequestInfo} or {URL}, makes a request and
 * for everything else, calls `WebAssembly.instantiate` directly.
 *
 * @param {{ module_or_path: InitInput | Promise<InitInput> }} module_or_path - Passing `InitInput` directly is deprecated.
 *
 * @returns {Promise<InitOutput>}
 */
export default function __wbg_init (module_or_path?: { module_or_path: InitInput | Promise<InitInput> } | InitInput | Promise<InitInput>): Promise<InitOutput>;
