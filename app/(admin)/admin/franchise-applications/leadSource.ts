// Заявки на франшизу: почта и «откуда пришёл» (source_meta с сайта, с 14.12.2026).

export type LeadSourceMeta = {
  referrer?: string;
  landing?: string;
  page?: string;
  utm_source?: string;
  utm_medium?: string;
  utm_campaign?: string;
  utm_content?: string;
  utm_term?: string;
  lang?: string;
  tz?: string;
} | null;

function hostOf(url: string): string | null {
  try {
    return new URL(url).hostname.replace(/^www\./, '');
  } catch {
    return null;
  }
}

/** Короткая подпись источника: «yandex.ru», «utm: vk · zima», «прямой заход»; null — данных нет (старые заявки). */
export function leadOrigin(meta: LeadSourceMeta): string | null {
  if (!meta) return null;
  if (meta.utm_source) {
    return 'utm: ' + meta.utm_source + (meta.utm_campaign ? ' · ' + meta.utm_campaign : '');
  }
  if (meta.referrer) return hostOf(meta.referrer) ?? meta.referrer;
  return 'прямой заход';
}

/** Ссылка «написать на почту» с темой и приветствием. */
export function mailtoHref(email: string, name: string): string {
  const subject = 'Франшиза Refocus';
  const body = `Здравствуйте, ${name}!\n\n`;
  return `mailto:${email}?subject=${encodeURIComponent(subject)}&body=${encodeURIComponent(body)}`;
}
