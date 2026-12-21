// source-connect: stores a connection to a data source for a user, on behalf
// of the integration (docs/connections.md, ground rules 2.12 and 3.10).
//
//   POST /functions/v1/source-connect
//     apikey: <secret key>
//     { source, owner_id, connection_id?, settings?, credentials? }
//     -> { connection_id }
//
// `source` names a data source of the registry (_shared/sources/index.ts).
// What `settings` and `credentials` hold depends on it; see its adapter page
// in docs/adapters/.

import { serveConnect } from "../_shared/adapter.ts";
import { SOURCES } from "../_shared/sources/index.ts";

serveConnect(SOURCES);
