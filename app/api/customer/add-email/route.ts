import { NextResponse, type NextRequest } from 'next/server'
import { sendTransactional } from '@/lib/email'
import { createEmailConfirmToken } from '@/lib/email-confirm-token'
import { createClient, createAdminClient } from '@/lib/supabase/server'
import { isBlockedSignupEmail } from '@/lib/throwaway-email'

/**
 * Lets a phone-auth customer attach an email to their account so we can send
 * them reminders and the welcome email via Resend.
 *
 * The address is NOT attached here. We mail it a confirmation link; the email
 * is only saved once that link is opened (see ./confirm/route.ts). Otherwise
 * anyone signed in could claim an address they do not own.
 */
export const dynamic = 'force-dynamic'

// Best-effort per-instance limit: 3 confirmation emails per user per hour.
const recentSends = new Map<string, number[]>()
function overLimit(userId: string, max = 3, windowMs = 60 * 60 * 1000): boolean {
  const now = Date.now()
  const recent = (recentSends.get(userId) ?? []).filter((t) => now - t < windowMs)
  if (recent.length >= max) {
    recentSends.set(userId, recent)
    return true
  }
  recent.push(now)
  recentSends.set(userId, recent)
  return false
}

export async function POST(request: NextRequest) {
  const supabase = await createClient()
  const {
    data: { user },
  } = await supabase.auth.getUser()
  if (!user) {
    return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })
  }

  let email: string
  try {
    const body = await request.json()
    email = String(body?.email ?? '').trim().toLowerCase()
  } catch {
    return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
  }

  if (!email || email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    return NextResponse.json({ error: 'invalid_email' }, { status: 400 })
  }
  if (isBlockedSignupEmail(email)) {
    return NextResponse.json(
      { error: 'invalid_email', message: 'Please use a permanent email address.' },
      { status: 400 }
    )
  }
  if (overLimit(user.id)) {
    return NextResponse.json(
      { error: 'rate_limited', message: 'Too many tries. Please wait a bit and try again.' },
      { status: 429 }
    )
  }

  const admin = await createAdminClient()
  const { data: profile } = await admin
    .from('profiles')
    .select('display_name')
    .eq('id', user.id)
    .maybeSingle()

  const site = process.env.NEXT_PUBLIC_SITE_URL ?? 'https://www.localpunchcard.io'
  const token = createEmailConfirmToken(user.id, email)

  await sendTransactional('customerConfirmEmail', email, {
    first_name: profile?.display_name ?? 'there',
    confirm_url: `${site}/api/customer/add-email/confirm?token=${encodeURIComponent(token)}`,
  })

  return NextResponse.json({ ok: true, pending: true })
}
