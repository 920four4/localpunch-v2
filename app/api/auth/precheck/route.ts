import { NextResponse, type NextRequest } from 'next/server'
import { isBlockedSignupEmail } from '@/lib/throwaway-email'

/**
 * Called by the login form before it asks Supabase for an email code, so a
 * throwaway or undeliverable address gets a clear message. This is a courtesy
 * check: Supabase Auth itself must also be protected (captcha) because the
 * form talks to it directly.
 */
export async function POST(request: NextRequest) {
  const body = await request.json().catch(() => ({}))
  if (isBlockedSignupEmail(body?.email)) {
    return NextResponse.json(
      { ok: false, error: 'Please use a permanent email address.' },
      { status: 400 }
    )
  }
  return NextResponse.json({ ok: true })
}
