// source-disconnect: deletes a connection with its synchronised data and
// files, whatever its data source, on behalf of the integration
// (docs/connections.md, ground rules 3.10).
//
//   POST /functions/v1/source-disconnect
//     apikey: <secret key>
//     { owner_id, connection_id }
//     -> { connection_id, status: "complete" | "more", files_deleted, rows_deleted }
//
// It works in batches: call it again while status is "more".

import { serveDisconnect } from "../_shared/adapter.ts";

serveDisconnect();
