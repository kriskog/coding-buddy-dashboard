// ESLint flat config for www/app.js (vanilla browser script, no build step, no npm dependencies).
// Run: pwsh -NoProfile -File tools\dev\Lint.ps1
const browser = [
  'window', 'document', 'localStorage', 'sessionStorage', 'fetch', 'console', 'setTimeout', 'clearTimeout',
  'setInterval', 'clearInterval', 'location', 'navigator', 'Intl', 'URLSearchParams', 'Blob', 'URL',
  'requestAnimationFrame', 'getComputedStyle', 'AbortController', 'matchMedia', 'history', 'performance', 'Event'
];

export default [{
  files: ['www/**/*.js'],
  languageOptions: {
    ecmaVersion: 2022,
    sourceType: 'script',
    globals: Object.fromEntries(browser.map((g) => [g, 'readonly']))
  },
  rules: {
    'no-undef': 'error',
    'no-unused-vars': ['warn', { caughtErrors: 'none' }],
    'no-empty': ['warn', { allowEmptyCatch: true }],
    'no-redeclare': 'error',
    'no-dupe-keys': 'error',
    'no-duplicate-case': 'error',
    'no-unreachable': 'error',
    'no-constant-condition': 'warn',
    'no-fallthrough': 'error',
    'no-self-assign': 'error',
    'no-shadow-restricted-names': 'error',
    'use-isnan': 'error',
    'valid-typeof': 'error',
    'eqeqeq': ['warn', 'smart'],
    'no-eval': 'error',
    'no-implied-eval': 'error',
    'no-unsafe-finally': 'error',
    'no-cond-assign': 'warn'
  }
}];
