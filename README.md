# Raid Deaths

ArcheAge Classic addon by **Ako/Defou1t**.

Counts how many times each raid (or party) member died, from joining the raid until leaving it, and lists the members with the most deaths on top. Finished raids are kept in a history.

Считает смерти каждого участника рейда или группы с момента входа в рейд до выхода из него. Сверху списка — кто умер больше всех. Законченные рейды сохраняются в истории. Подробное описание на русском — в `README.txt`.

## How it counts

- Counting starts by itself when you join a raid or party.
- A death is a member's health reaching 0 after they were seen alive. The addon checks twice a second, and 0 must hold for two checks in a row. Lying dead is one death; after a resurrection the member can die again.
- Going offline is not a death. Members who leave keep their deaths in the list.
- The game gives addons the health of nearby members only, so a death far away from you is not seen.
- A raid ends only when the game says you left the raid, were kicked, or the raid was disbanded. Death, teleport or a loading screen do not end it. A finished raid goes into the history, up to 30 raids.
- If you restart the game mid-raid, counting continues. A raid you left by closing the game is closed if you come back more than 3 hours later.

## Window

The **Deaths** button opens the list; Shift + drag moves the button.
- The list has pages of 15.
- **Older raid / Newer / Current** browse the history.
- **Reset** (press twice within 5 s) clears the current raid's counts or deletes a past raid.

Data is kept in `Documents\AAClassic\Addon\raid_deaths_data.lua`, outside the addon folder, so updates do not touch it.
