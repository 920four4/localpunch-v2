import { NextResponse, type NextRequest } from 'next/server'
import { sendTransactional } from '@/lib/email'
import { readEmailConfirmToken } from '@/lib/email-confirm-token'
import { createAdminClient } from '@/lib/supabase/server'

/**
 * Landing point for the link mailed by POST /api/customer/add-email. Opening
 * it proves the inbox, so only now is the email attached to the account.
 */
export const dynamic = 'force-dynamic'

export async function GET(request: NextRequest) {
  const site = process.env.NEXT_PUBLIC_SITE_URL ?? 'https://www.localpunchcard.io'
  const token = new URL(request.url).searchParams.get('token') ?? ''
  const claim = readEmailConfirmToken(token)
  if (!claim) {
    return NextResponse.redirect(`${site}/wallet?email=expired`)
  }

  const admin = await createAdminClient()
  const { data: existing, error: lookupErr } = await admin.auth.admin.getUserById(claim.userId)
  if (lookupErr || !existing?.user) {
    return NextResponse.redirect(`${site}/wallet?email=expired`)
  }

  // Already attached (link opened twice): nothing more to do.
  if (existing.user.email?.toLowerCase() === claim.email) {
    return NextResponse.redirect(`${site}/wallet?email=confirmed`)
  }

  const alreadyHadEmail = Boolean(existing.user.email)

  const { error: updateErr } = await admin.auth.admin.updateUserById(claim.userId, {
    email: claim.email,
    email_confirm: true,
  })
  if (updateErr) {
    console.error('[add-email] confirm failed:', updateErr.message)
    return NextResponse.redirect(`${site}/wallet?email=failed`)
  }

  await admin.from('profiles').update({ marketing_consent: true }).eq('id', claim.userId)

  if (!alreadyHadEmail) {
    const { data: profile } = await admin
      .from('profiles')
      .select('display_name')
      .eq('id', claim.userId)
      .maybeSingle()
    await sendTransactional('customerWelcome', claim.email, {
      first_name: profile?.display_name ?? 'there',
      wallet_url: `${site}/wallet`,
    })
  }

  return NextResponse.redirect(`${site}/wallet?email=confirmed`)
}
