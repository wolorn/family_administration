// ============================================================ //
// Edge Function : birthday-notify                              //
//                                                              //
// Envoie à UN abonné l'email « anniversaires du jour ».        //
// Appelée par Postgres (pg_net) depuis                         //
// send_birthday_notifications() (migration 18) : le navigateur //
// ne la voit jamais. Un email par destinataire : la liste des  //
// abonnés n'est jamais divulguée entre eux.                    //
//                                                              //
// Déploiement : supabase functions deploy birthday-notify      //
// (réutilise SMTP_USER, SMTP_PASS, NOTIFY_FROM_EMAIL et        //
// EDGE_SHARED_SECRET déjà configurés).                         //
// ============================================================ //

import nodemailer from 'npm:nodemailer@6.9.13';

interface BirthdayPerson {
  name?: string;
  age?: number;
}

interface BirthdayBody {
  email?: string;
  birthdays?: BirthdayPerson[];
  date?: string;
}

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};

function escapeHtml(s: string): string {
  return s
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }
  if (req.method !== 'POST') {
    return new Response(JSON.stringify({ error: 'Method not allowed' }), {
      status: 405,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }

  // Même secret partagé que les autres fonctions (migration 12).
  const edgeSecret = Deno.env.get('EDGE_SHARED_SECRET');
  const providedSecret = req.headers.get('x-webhook-secret');
  if (!edgeSecret || providedSecret !== edgeSecret) {
    return new Response(JSON.stringify({ error: 'Non autorisé' }), {
      status: 401,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }

  const smtpUser = Deno.env.get('SMTP_USER');
  const smtpPass = Deno.env.get('SMTP_PASS');
  const fromEmail = Deno.env.get('NOTIFY_FROM_EMAIL');
  if (!smtpUser || !smtpPass || !fromEmail) {
    return new Response(
      JSON.stringify({ error: 'Notification non configurée (secrets manquants)' }),
      { status: 500, headers: { ...corsHeaders, 'Content-Type': 'application/json' } },
    );
  }

  let body: BirthdayBody;
  try {
    body = await req.json();
  } catch {
    return new Response(JSON.stringify({ error: 'Corps invalide' }), {
      status: 400,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }

  const email = (body.email ?? '').trim();
  const people = Array.isArray(body.birthdays) ? body.birthdays : [];
  if (!email || people.length === 0) {
    return new Response(JSON.stringify({ error: 'Paramètres invalides' }), {
      status: 400,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }

  const dateFr = body.date
    ? new Date(body.date + 'T00:00:00Z').toLocaleDateString('fr-FR', {
        weekday: 'long', day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC',
      })
    : '';

  const items = people
    .map((p) => {
      const name = escapeHtml(String(p.name ?? ''));
      const age = Number.isFinite(p.age) ? ` (${p.age} ans)` : '';
      return `<li style="margin:6px 0;"><strong>${name}</strong>${age}</li>`;
    })
    .join('');

  const pluriel = people.length > 1 ? 's' : '';
  const html = `
  <div style="font-family:sans-serif;max-width:480px;">
    <h2 style="margin-bottom:8px;">🎂 Anniversaire${pluriel} du jour</h2>
    ${dateFr ? `<p style="color:#475569;">${escapeHtml(dateFr)}</p>` : ''}
    <p>Aujourd'hui, la famille fête l'anniversaire de :</p>
    <ul style="padding-left:20px;">${items}</ul>
    <p style="color:#64748b;font-size:13px;">
      Vous recevez cet email car vous avez activé les notifications
      d'anniversaire sur le site. Pour les désactiver : décochez la case
      dans votre fiche.
    </p>
  </div>`;

  const port = Number(Deno.env.get('SMTP_PORT') ?? '587');
  const transporter = nodemailer.createTransport({
    host: Deno.env.get('SMTP_HOST') ?? 'smtp.protonmail.ch',
    port,
    secure: port === 465,
    auth: { user: smtpUser, pass: smtpPass },
  });

  try {
    await transporter.sendMail({
      from: fromEmail,
      to: email,
      subject:
        people.length > 1
          ? `🎂 ${people.length} anniversaires aujourd'hui`
          : '🎂 Un anniversaire aujourd\'hui',
      html,
    });
  } catch (err) {
    return new Response(
      JSON.stringify({ error: 'Envoi impossible', detail: String(err?.message ?? err) }),
      { status: 502, headers: { ...corsHeaders, 'Content-Type': 'application/json' } },
    );
  }

  return new Response(JSON.stringify({ ok: true }), {
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
});
