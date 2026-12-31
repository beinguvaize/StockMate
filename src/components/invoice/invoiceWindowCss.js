// Only for the full window: it prints that window and hides everything else. An
// inline preview must not bring it along, or the receipt opened over it prints blank.
export const WINDOW_CSS = `
        @media print {
          @page { size: A4; margin: 12mm 10mm; }
          html, body {
            background: white !important;
            margin: 0 !important;
            padding: 0 !important;
            -webkit-print-color-adjust: exact !important;
            print-color-adjust: exact !important;
          }
          /* Empty filler rows are screen-only; dynamic page at print */
          #invoice-template-portal .print-empty-row { display: none !important; }
          /* Keep logical blocks from splitting across pages */
          #invoice-print-area table { page-break-inside: auto; }
          #invoice-print-area tr { page-break-inside: avoid; page-break-after: auto; }
          #invoice-print-area thead { display: table-header-group; }
          #invoice-print-area tfoot { display: table-footer-group; }
          /* Kill app root + every other body child — only this portal prints */
          body > *:not(#invoice-template-portal) { display: none !important; }
          #invoice-template-portal {
            position: static !important;
            inset: auto !important;
            background: #fff !important;
            backdrop-filter: none !important;
            -webkit-backdrop-filter: none !important;
            overflow: visible !important;
            padding: 0 !important;
            margin: 0 !important;
            display: block !important;
            height: auto !important;
          }
          #invoice-template-portal .print\\:hidden,
          #invoice-template-portal .print-hidden {
            display: none !important;
          }
          /* Flatten flex shell so the sheet renders in normal flow */
          #invoice-template-portal,
          #invoice-template-portal > div,
          #invoice-template-portal > div > div {
            flex: initial !important;
            display: block !important;
            overflow: visible !important;
            padding: 0 !important;
            margin: 0 !important;
            width: 100% !important;
            height: auto !important;
            max-height: none !important;
          }
          #invoice-print-area {
            transform: none !important;
            box-shadow: none !important;
            margin: 0 !important;
            width: 100% !important;
            min-height: 0 !important;
            height: auto !important;
            padding: 0 !important;
          }
          div[style*="background: #7c3aed"],
          div[style*="background: rgb(124, 58, 237)"] {
             background-color: #7c3aed !important;
             color-adjust: exact;
          }
        }
        
        .animate-fade-in {
          animation: fadeIn 0.3s ease-out forwards;
        }
        
        @keyframes fadeIn {
          from { opacity: 0; transform: translateY(10px); }
          to { opacity: 1; transform: translateY(0); }
        }

        /* Hide scrollbars for the invoice viewer */
        .no-scrollbar::-webkit-scrollbar {
          display: none;
        }
        .no-scrollbar {
          -ms-overflow-style: none;
          scrollbar-width: none;
        }
      `;
