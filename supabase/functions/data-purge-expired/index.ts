// data-purge-expired: Deletes the caller's expired data (ground rules 5.1).

import { serve } from "../_shared/engine.ts";
import { dataPurgeExpired } from "../_shared/data.ts";

serve(dataPurgeExpired);
