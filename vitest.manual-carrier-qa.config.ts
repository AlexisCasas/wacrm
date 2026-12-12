// Synthetic component QA ONLY. This config is not used by the app build,
// production, ordinary unit suites or any deployment job.
// Compile the frontend preview gates explicitly ON inside isolated UI tests;
// all server-side WRITE flags remain false in GitHub Actions.
import { mergeConfig, defineConfig } from "vitest/config";
import baseConfig from "./vitest.config";

export default mergeConfig(baseConfig, defineConfig({
  define: {
    "process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW": JSON.stringify("true"),
    "process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING": JSON.stringify("true"),
    "process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS": JSON.stringify("true"),
  },
}));
