/**
 * Sign-up address checks: refuse throwaway inboxes and addresses that can
 * never receive mail, so people cannot create dummy accounts with them.
 */
import { isDisposableEmailDomain } from "disposable-email-domains-js";

// Throwaway domains the package's list misses.
const ALSO = new Set([
  "clcluu.com", // Jan 2027 probe
  "guerrillamailblock.com", // Jan 2027 probe
]);

// Reserved names (RFC 2606 / RFC 6761) that never deliver mail.
const RESERVED_TLDS = [".example", ".test", ".invalid", ".localhost", ".local"];
const RESERVED_DOMAINS = new Set(["example.com", "example.org", "example.net", "localhost"]);

export function isThrowawayDomain(domain: string): boolean {
  const d = domain.trim().toLowerCase();
  return ALSO.has(d) || isDisposableEmailDomain(d);
}

export function isUndeliverableDomain(domain: string): boolean {
  const d = domain.trim().toLowerCase();
  if (!d || !d.includes(".")) return true;
  if (RESERVED_DOMAINS.has(d)) return true;
  return RESERVED_TLDS.some((tld) => d.endsWith(tld));
}

/** True when a sign-up with this address should be refused. */
export function isBlockedSignupEmail(email: unknown): boolean {
  if (typeof email !== "string") return true;
  const at = email.lastIndexOf("@");
  if (at <= 0 || at === email.length - 1) return true;
  const domain = email.slice(at + 1);
  return isUndeliverableDomain(domain) || isThrowawayDomain(domain);
}
