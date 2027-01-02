import { defineConfig } from "@playwright/test";
import { browserLearningFolder } from "./tests/browser/learning-folder.mjs";
export default defineConfig({
  testDir: "tests/browser",
  workers: 2,
  outputDir: "test-results/chromium",
  reporter: [["list"], ["json", { outputFile: "test-results/browser.json" }]],
  use: {
    baseURL: "http://127.0.0.1:5197",
    locale: "ja-JP",
    trace: "retain-on-failure",
  },
  webServer: {
    // 手元の環境変数を引き継がず、本物の学習記録にテストの記録を混ぜない。
    env: { QUILNA_LEARNING_DIR: browserLearningFolder },
    command: "node scripts/browser-dev-server.mjs 5197",
    wait: { stdout: /QUILNA_BROWSER_SERVER_READY 5197\b/ },
    reuseExistingServer: false,
  },
  projects: [
    { name: "desktop", use: { viewport: { width: 1440, height: 1000 } } },
    {
      name: "mobile",
      use: { viewport: { width: 390, height: 844 }, isMobile: true },
    },
  ],
});
