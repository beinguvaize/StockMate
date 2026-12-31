import js from '@eslint/js'
import globals from 'globals'
import reactHooks from 'eslint-plugin-react-hooks'
import reactRefresh from 'eslint-plugin-react-refresh'
import react from 'eslint-plugin-react'
import { defineConfig, globalIgnores } from 'eslint/config'

export default defineConfig([
  // src/lib/rustcore/pkg is wasm-pack output, checked in as generated (see its README).
  // mobile_app/build is left by `flutter test`/`flutter build`: it holds other
  // packages' scripts, which CI's clean checkout never sees.
  globalIgnores(['dist', 'src/lib/rustcore/pkg', 'mobile_app/build']),
  {
    files: ['**/*.{js,jsx}'],
    plugins: { react },
    extends: [
      js.configs.recommended,
      reactHooks.configs.flat.recommended,
      reactRefresh.configs.vite,
    ],
    languageOptions: {
      ecmaVersion: 2020,
      globals: {
        ...globals.browser,
        // process used in a few Vite-defined env checks
        process: 'readonly',
      },
      parserOptions: {
        ecmaVersion: 'latest',
        ecmaFeatures: { jsx: true },
        sourceType: 'module',
      },
    },
    rules: {
      // ── Crash class: undefined refs (errors) ──────────────────────────
      // no-undef (core) misses JSX components; react/jsx-no-undef catches
      // `<UndefinedComponent/>`. jsx-uses-vars stops JSX-only imports being
      // flagged as unused. This is the LayoutGrid-crash guard.
      'no-undef': 'error',
      'react/jsx-no-undef': 'error',
      'react/jsx-uses-vars': 'error',
      // react-hooks/rules-of-hooks stays error (from recommended preset)

      // ── Dead code: warn only ──────────────────────────────────────────
      'no-unused-vars': ['warn', {
        varsIgnorePattern: '^[A-Z_]',
        argsIgnorePattern: '^_',
        caughtErrorsIgnorePattern: '^_',
      }],
      'no-empty': 'warn',
      'no-useless-escape': 'warn',

      // ── HMR hint — not a runtime bug ─────────────────────────────────
      'react-refresh/only-export-components': ['warn', { allowConstantExport: true }],

      // ── React Compiler diagnostics — downgrade to warn ───────────────
      // These fire on patterns the compiler can't optimise; not runtime bugs.
      'react-hooks/static-components':              'warn',
      'react-hooks/purity':                         'warn',
      'react-hooks/set-state-in-effect':            'warn',
      'react-hooks/immutability':                   'warn',
      'react-hooks/preserve-manual-memoization':    'warn',
      'react-hooks/hooks':                          'warn',
      'react-hooks/use-memo':                       'warn',
      'react-hooks/void-use-memo':                  'warn',
      'react-hooks/set-state-in-render':            'warn',
    },
  },
])
