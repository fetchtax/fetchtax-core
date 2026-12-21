// The registry of data sources (ground rules 2.12): the one list that
// source-connect reads. A new adapter adds its signing module here; it adds
// no edge function. The key is the connection's `source`.

import type { Sources } from "../adapter.ts";
import { paypal } from "./paypal.ts";
import { shopify } from "./shopify.ts";
import { stripe } from "./stripe.ts";

export const SOURCES: Sources = Object.freeze({
  [paypal.source]: paypal,
  [shopify.source]: shopify,
  [stripe.source]: stripe,
});
