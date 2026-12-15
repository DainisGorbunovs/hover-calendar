//! Public holiday rules: U.S. federal holidays (1997+) and UK GOV.UK bank holiday JSON schedules.

use chrono::{Datelike, Days, NaiveDate, Weekday};
use serde::Deserialize;
use std::collections::{BTreeMap, HashMap};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HolidayRegion {
    UnitedStates,
    EnglandAndWales,
    Scotland,
    NorthernIreland,
}

impl HolidayRegion {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::UnitedStates => "united-states",
            Self::EnglandAndWales => "england-and-wales",
            Self::Scotland => "scotland",
            Self::NorthernIreland => "northern-ireland",
        }
    }

    pub fn from_str(id: &str) -> Option<Self> {
        match id {
            "united-states" => Some(Self::UnitedStates),
            "england-and-wales" => Some(Self::EnglandAndWales),
            "scotland" => Some(Self::Scotland),
            "northern-ireland" => Some(Self::NorthernIreland),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct HolidayDay {
    pub year: i32,
    pub month: u32,
    pub day: u32,
}

impl HolidayDay {
    pub fn from_iso(iso: &str) -> Option<Self> {
        let mut parts = iso.split('-');
        let year = parts.next()?.parse::<i32>().ok()?;
        let month = parts.next()?.parse::<u32>().ok()?;
        let day = parts.next()?.parse::<u32>().ok()?;
        if parts.next().is_some() {
            return None;
        }
        Some(Self { year, month, day })
    }

    fn from_naive(d: NaiveDate) -> Self {
        Self {
            year: d.year(),
            month: d.month(),
            day: d.day(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HolidayEntry {
    pub day: HolidayDay,
    pub names: Vec<String>,
}

/// Nationwide U.S. federal holiday rules for the ordinary Monday–Friday schedule (1997+).
pub fn us_federal_holidays(year: i32) -> Vec<HolidayEntry> {
    if year < 1997 {
        return Vec::new();
    }
    let mut map: BTreeMap<HolidayDay, Vec<String>> = BTreeMap::new();
    let add = |map: &mut BTreeMap<HolidayDay, Vec<String>>, name: String, date: NaiveDate| {
        map.entry(HolidayDay::from_naive(date))
            .or_default()
            .push(name);
    };

    let fixed = |map: &mut BTreeMap<HolidayDay, Vec<String>>, name: &str, month: u32, day: u32| {
        let Some(date) = NaiveDate::from_ymd_opt(year, month, day) else {
            return;
        };
        add(map, name.to_string(), date);
        let observed = match date.weekday() {
            Weekday::Sat => date.checked_sub_days(Days::new(1)),
            Weekday::Sun => date.checked_add_days(Days::new(1)),
            _ => None,
        };
        if let Some(obs) = observed {
            add(map, format!("{name} (observed)"), obs);
        }
    };

    let nth_weekday = |map: &mut BTreeMap<HolidayDay, Vec<String>>,
                       name: &str,
                       month: u32,
                       weekday: Weekday,
                       ordinal: i32| {
        if let Some(date) = nth_weekday_of_month(year, month, weekday, ordinal) {
            add(map, name.to_string(), date);
        }
    };

    fixed(&mut map, "New Year’s Day", 1, 1);
    nth_weekday(&mut map, "Martin Luther King Jr. Day", 1, Weekday::Mon, 3);
    nth_weekday(&mut map, "Washington’s Birthday", 2, Weekday::Mon, 3);
    nth_weekday(&mut map, "Memorial Day", 5, Weekday::Mon, -1);
    if year >= 2021 {
        fixed(&mut map, "Juneteenth National Independence Day", 6, 19);
    }
    fixed(&mut map, "Independence Day", 7, 4);
    nth_weekday(&mut map, "Labor Day", 9, Weekday::Mon, 1);
    nth_weekday(&mut map, "Columbus Day", 10, Weekday::Mon, 2);
    fixed(&mut map, "Veterans Day", 11, 11);
    nth_weekday(&mut map, "Thanksgiving Day", 11, Weekday::Thu, 4);
    fixed(&mut map, "Christmas Day", 12, 25);

    map.into_iter()
        .map(|(day, names)| HolidayEntry { day, names })
        .collect()
}

/// Compute U.S. federal holidays across all given years (including adjacent years for Dec 31 observed NYD).
pub fn us_federal_holidays_for_years(years: &[i32]) -> Vec<HolidayEntry> {
    let mut expanded: Vec<i32> = years.iter().flat_map(|&y| [y - 1, y, y + 1]).collect();
    expanded.sort_unstable();
    expanded.dedup();
    let mut map: BTreeMap<HolidayDay, Vec<String>> = BTreeMap::new();
    for year in expanded {
        for entry in us_federal_holidays(year) {
            map.entry(entry.day).or_default().extend(entry.names);
        }
    }
    map.into_iter()
        .map(|(day, names)| HolidayEntry { day, names })
        .collect()
}

fn nth_weekday_of_month(year: i32, month: u32, weekday: Weekday, ordinal: i32) -> Option<NaiveDate> {
    if ordinal > 0 {
        let first = NaiveDate::from_ymd_opt(year, month, 1)?;
        let diff = (weekday.num_days_from_monday() as i32
            - first.weekday().num_days_from_monday() as i32)
            .rem_euclid(7);
        let day = 1 + diff + (ordinal - 1) * 7;
        NaiveDate::from_ymd_opt(year, month, day as u32)
    } else if ordinal == -1 {
        let next_month = if month == 12 {
            NaiveDate::from_ymd_opt(year + 1, 1, 1)?
        } else {
            NaiveDate::from_ymd_opt(year, month + 1, 1)?
        };
        let last = next_month.checked_sub_days(Days::new(1))?;
        let diff = (last.weekday().num_days_from_monday() as i32
            - weekday.num_days_from_monday() as i32)
            .rem_euclid(7);
        last.checked_sub_days(Days::new(diff as u64))
    } else {
        None
    }
}

#[derive(Deserialize)]
struct UkSchedule {
    events: Vec<UkEvent>,
}

#[derive(Deserialize)]
struct UkEvent {
    date: String,
    title: String,
    notes: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UkScheduleEntries {
    pub entries: Vec<HolidayEntry>,
    pub min_year: Option<i32>,
    pub max_year: Option<i32>,
}

/// Parse UKBankHolidays.json for a specific region key (`england-and-wales`, `scotland`, `northern-ireland`).
pub fn uk_bank_holidays(json_bytes: &[u8], region_id: &str) -> Result<UkScheduleEntries, serde_json::Error> {
    let schedules: HashMap<String, UkSchedule> = serde_json::from_slice(json_bytes)?;
    let mut map: BTreeMap<HolidayDay, Vec<String>> = BTreeMap::new();
    if let Some(schedule) = schedules.get(region_id) {
        for event in &schedule.events {
            let Some(day) = HolidayDay::from_iso(&event.date) else {
                continue;
            };
            let label = if event.notes.is_empty()
                || event
                    .title
                    .to_lowercase()
                    .contains(&event.notes.to_lowercase())
            {
                event.title.clone()
            } else {
                format!("{} ({})", event.title, event.notes)
            };
            map.entry(day).or_default().push(label);
        }
    }
    let min_year = map.keys().map(|d| d.year).min();
    let max_year = map.keys().map(|d| d.year).max();
    let entries = map
        .into_iter()
        .map(|(day, names)| HolidayEntry { day, names })
        .collect();
    Ok(UkScheduleEntries {
        entries,
        min_year,
        max_year,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn us_federal_2026_observed_july_4() {
        // July 4, 2026 is a Saturday → observed Friday July 3, 2026.
        let entries = us_federal_holidays(2026);
        let july3 = entries
            .iter()
            .find(|e| e.day == HolidayDay { year: 2026, month: 7, day: 3 })
            .expect("July 3 observed");
        assert!(july3.names.iter().any(|n| n == "Independence Day (observed)"));
        let thanksgiving = entries
            .iter()
            .find(|e| e.day == HolidayDay { year: 2026, month: 11, day: 26 })
            .expect("Thanksgiving 2026");
        assert_eq!(thanksgiving.names, vec!["Thanksgiving Day"]);
    }

    #[test]
    fn us_juneteenth_starts_2021() {
        assert!(!us_federal_holidays(2020)
            .iter()
            .any(|e| e.day.month == 6 && e.day.day == 19));
        assert!(us_federal_holidays(2021)
            .iter()
            .any(|e| e.day.month == 6 && e.day.day == 19));
    }
}
