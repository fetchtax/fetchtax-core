// export-run: Runs an export job step by step until its time budget has passed. See docs/export.md.

import { serve } from "../_shared/engine.ts";
import { exportRun } from "../_shared/export.ts";

serve(exportRun, { setting: "EXPORT_TIME_BUDGET_MS", defaultMs: 25_000 });
