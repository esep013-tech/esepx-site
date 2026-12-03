// Одна проверка «робот работает у фирмы» для всех функций (то же правило — SQL private.robot_on и robotOn() в кабинете):
// подключён (enabled), настроен (status = 'active') и, если это пробный период, срок ещё не кончился.
export const ROBOT_LINK_COLS = 'company_id,status,enabled,is_trial,trial_until';

export function robotOn(l: { status?: string | null; enabled?: boolean | null; is_trial?: boolean | null; trial_until?: string | null } | null | undefined, now = Date.now()): boolean {
  if (!l || !l.enabled || l.status !== 'active') return false;
  return !l.is_trial || !l.trial_until || Date.parse(l.trial_until) > now;
}
