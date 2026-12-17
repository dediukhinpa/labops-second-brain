"""Source type weights and temporal decay for recall scoring."""

# Прежние 2.0 у решений против 1.0 у справочных заметок перебивали смысл запроса:
# K=10 даёт первому месту против десятого лишь 1.8 раза. Замер 2026-12-17 на живом
# хосте, 14 запросов с известной целью: точная справочная заметка стояла 3-16-й, а
# агенты берут 1-2 первых результата. С весами ниже цель первая в 8 случаях вместо 4,
# в первых трёх -- в 12 вместо 8. Тип заметки здесь тай-брейк, как и свежесть.
# handoff -- сырой хвост дневника, он не должен вытеснять готовые заметки.
SOURCE_WEIGHTS: dict[str, float] = {
    "error-pattern": 3.0,
    "protocol": 1.5,
    "decision": 1.2,
    "project": 1.1,
    "knowledge": 1.1,
    "external": 1.0,
    "handoff": 0.5,
    "daily": 0.0,  # excluded from semantic search
}

# Hours thresholds for temporal decay buckets
_HOURS_1_DAY = 24
_HOURS_7_DAYS = 168
_HOURS_30_DAYS = 720


def temporal_decay(hours_ago: float) -> float:
    """Compute temporal decay multiplier based on document age.

    Прежние 1.5..0.9 давали разброс 67% и умножались на сжатые RRF-ранги, у
    которых разброс по всему корпусу был 22%. Возраст заметки поэтому всегда
    перебивал смысл запроса: recall возвращал свежие decision-заметки почти
    безотносительно того, что спросили (замер 2026-09-02). Свежесть должна
    быть тай-брейком между сопоставимыми по смыслу заметками, а не главным
    множителем -- отсюда узкий диапазон.

    Args:
        hours_ago: Hours since the document was last updated.

    Returns:
        Decay multiplier (1.10 for fresh, down to 0.98 for old).
    """
    if hours_ago < _HOURS_1_DAY:
        return 1.10
    if hours_ago < _HOURS_7_DAYS:
        return 1.05
    if hours_ago < _HOURS_30_DAYS:
        return 1.00
    return 0.98
