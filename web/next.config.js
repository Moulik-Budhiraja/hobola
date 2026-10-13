/**
 * Run `build` or `dev` with `SKIP_ENV_VALIDATION` to skip env validation. This is especially useful
 * for Docker builds.
 */
import "./src/env.js";

/** @type {import("next").NextConfig} */
const config = {
  experimental: {
    // Pages get their data from the client's cache, so a page the browser
    // has already loaded can be shown again without asking the server.
    staleTimes: { dynamic: 300, static: 300 },
  },
};

export default config;
