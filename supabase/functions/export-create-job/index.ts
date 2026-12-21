// export-create-job: Creates a DATEV EXTF export job. See docs/export.md.

import { serve } from "../_shared/engine.ts";
import { exportCreateJob } from "../_shared/export.ts";

serve(exportCreateJob);
