import { createHmac, timingSafeEqual } from 'node:crypto'

// Signed, expiring "this person asked to attach <email> to account <uid>"
// tokens for the add-email confirmation link. Stateless: the link itself is
// the proof that whoever opened it can read that inbox.

const PURPOSE = 'confirm-added-email:v1:'
const TOKEN_TTL_MS = 24 * 60 * 60 * 1000

function secret(): string {
  // A dedicated secret if set; otherwise a server-only key every deployment has.
  const value = process.env.EMAIL_CONFIRM_SECRET || process.env.SUPABASE_SERVICE_ROLE_KEY
  if (!value) throw new Error('No signing secret configured for email confirmation')
  return value
}

function sign(payload: string): string {
  return createHmac('sha256', secret()).update(PURPOSE + payload).digest('hex')
}

export function createEmailConfirmToken(userId: string, email: string, now = Date.now()): string {
  const payload = Buffer.from(
    JSON.stringify({ uid: userId, email, exp: now + TOKEN_TTL_MS })
  ).toString('base64url')
  return `${payload}.${sign(payload)}`
}

export function readEmailConfirmToken(
  token: string,
  now = Date.now()
): { userId: string; email: string } | null {
  const [payload, sig] = token.split('.')
  if (!payload || !sig) return null
  const expected = sign(payload)
  if (sig.length !== expected.length) return null
  if (!timingSafeEqual(Buffer.from(sig), Buffer.from(expected))) return null
  try {
    const data = JSON.parse(Buffer.from(payload, 'base64url').toString()) as {
      uid?: unknown
      email?: unknown
      exp?: unknown
    }
    if (typeof data.uid !== 'string' || typeof data.email !== 'string') return null
    if (typeof data.exp !== 'number' || data.exp < now) return null
    return { userId: data.uid, email: data.email }
  } catch {
    return null
  }
}
