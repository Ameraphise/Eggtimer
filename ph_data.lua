--[[
    ph_data.lua - placeholder (PH) -> NM respawn window table for nmtimer.

    Key   : the PH's in-game name. Capitalisation does not matter ("Clipper" and "clipper" are the same).
    Fields:
        nm   (string)  Display name of the NM this PH can spawn.
        min  (number)  Seconds after the PH dies until the window OPENS.
        max  (number)  Seconds after the PH dies until the window CLOSES.
        zone (string)  OPTIONAL. Only match in this zone (exact zone name, e.g. "Valkurm Dunes").
                       Needed when the same PH name exists in several zones.

    If several NMs share a PH name, give a list of entries instead (see the second example).

    THESE ROWS ARE PLACEHOLDERS. Replace them with real Phoenix values
    (see the notes that came with this addon on where to find them).
--]]

return {
    ['clipper'] = { nm = 'Cargo Crab Colin', min = 780, max = 810 },

    ['another placeholder'] = {
        { nm = 'First NM',  zone = 'Example Zone A', min = 900, max = 960 },
        { nm = 'Second NM', zone = 'Example Zone B', min = 600, max = 660 },
    },
}
