// Only for fixtures.test.jsx (see there): the repo's own config finds tests under src/ only.
import base from '../../../vitest.config.js';

export default { ...base, test: { ...base.test, include: ['desktop-rs/page/tests/*.test.jsx'] } };
