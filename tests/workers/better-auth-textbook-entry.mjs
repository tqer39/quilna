// Test-only combination: real Better Auth with offline Google and whole-book mocks.
import { createAuthBridge } from "../../workers/better-auth.mjs";
export { AccountVault } from "./textbook-entry.mjs";
export default {
  fetch(request, env) {
    return createAuthBridge(env, {
      credentialsEnabled: true,
      allowedEmails: ["a@example.test", "b@example.test"],
    }).fetch(request);
  },
};
