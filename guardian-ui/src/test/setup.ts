import "@testing-library/jest-dom/vitest";
import { afterEach } from "vitest";
import { cleanup } from "@testing-library/react";

// Without `test.globals` enabled, Testing Library's automatic afterEach
// cleanup never registers, so unmount explicitly between tests.
afterEach(() => cleanup());

// jsdom does not implement scrollIntoView; Chat.tsx calls it to keep the
// message thread scrolled to the latest turn.
if (!Element.prototype.scrollIntoView) {
  Element.prototype.scrollIntoView = () => {};
}
