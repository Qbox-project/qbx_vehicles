assert(lib.checkDependency('qbx_core', '1.2.0', true))
lib.versionCheck('Qbox-project/qbx_vehicles')

---@class ErrorResult
---@field code string
---@field message string

---@enum State
local State = {
    OUT = 0,
    GARAGED = 1,
    IMPOUNDED = 2
}

local triggerEventHooks = require '@qbx_core.modules.hooks'

---Resolves to false if the column coords is missing and cannot be added
local coordsColumnExists = promise.new()

---@param plate any
---@return any
local function trimPlate(plate)
    if type(plate) ~= 'string' then return plate end
    return qbx.string.trim(plate)
end

---Returns true if the given plate exists
---@param plate string
---@return boolean
local function doesEntityPlateExist(plate)
    if type(plate) ~= 'string' then return false end
    local result = MySQL.scalar.await('SELECT 1 FROM player_vehicles WHERE plate = ? LIMIT 1', {
        trimPlate(plate)
    })
    return result ~= nil
end

exports('DoesPlayerVehiclePlateExist', doesEntityPlateExist)

---@class PlayerVehicle
---@field id number
---@field citizenid? string
---@field modelName string
---@field garage string
---@field state State
---@field depotPrice integer
---@field props table ox_lib properties table
---@field coords table vector4

---@class PlayerVehiclesFilters
---@field citizenid? string
---@field states? State|State[]
---@field garage? string

---@class PlayerVehiclesInternalFilters: PlayerVehiclesFilters
---@field vehicleId? number

---@param filters? PlayerVehiclesInternalFilters
---@return string whereClause, any[] placeholders
local function buildWhereClause(filters)
    if not filters then
        return '', {}
    end
    local placeholders = {}
    local whereClauseCrumbs = {}
    if filters.vehicleId then
        whereClauseCrumbs[#whereClauseCrumbs+1] = 'id = ?'
        placeholders[#placeholders+1] = filters.vehicleId
    end
    if filters.citizenid then
        whereClauseCrumbs[#whereClauseCrumbs+1] = 'citizenid = ?'
        placeholders[#placeholders+1] = filters.citizenid
    end
    if filters.garage then
        whereClauseCrumbs[#whereClauseCrumbs+1] = 'garage = ?'
        placeholders[#placeholders+1] = filters.garage
    end
    if filters.states then
        if type(filters.states) ~= 'table' then
            ---@diagnostic disable-next-line: assign-type-mismatch
            filters.states = {filters.states}
        end
        if #filters.states > 0 then
            local statePlaceholders = {}
            for i = 1, #filters.states do
                placeholders[#placeholders+1] = filters.states[i]
                statePlaceholders[i] = 'state = ?'
            end
            whereClauseCrumbs[#whereClauseCrumbs+1] = string.format('(%s)', table.concat(statePlaceholders, ' OR '))
        end
    end

    return string.format(' WHERE %s', table.concat(whereClauseCrumbs, ' AND ')), placeholders
end

---@param filters? PlayerVehiclesInternalFilters
---@return PlayerVehicle[]
local function getPlayerVehiclesInternal(filters)
    local columns = 'id, citizenid, vehicle, mods, garage, state, depotprice'
    if Citizen.Await(coordsColumnExists) then columns = columns .. ', coords' end
    local query = ('SELECT %s FROM player_vehicles'):format(columns)
    local whereClause, placeholders = buildWhereClause(filters)
    lib.print.debug(query .. whereClause)
    local results = MySQL.query.await(query .. whereClause, placeholders)
    local ownedVehicles = {}
    for _, data in pairs(results) do
        ownedVehicles[#ownedVehicles+1] = {
            id = data.id,
            citizenid = data.citizenid,
            modelName = data.vehicle,
            garage = data.garage,
            state = data.state,
            depotPrice = data.depotprice,
            props = json.decode(data.mods),
            coords = json.decode(data.coords)
        }
    end
    return ownedVehicles
end

---@param filters? PlayerVehiclesFilters
---@return PlayerVehicle[]
local function getPlayerVehicles(filters)
    ---@diagnostic disable-next-line: param-type-mismatch
    return getPlayerVehiclesInternal(filters)
end

exports('GetPlayerVehicles', getPlayerVehicles)

---@param vehicleId number
---@param filters? PlayerVehiclesFilters
---@return PlayerVehicle?
local function getPlayerVehicle(vehicleId, filters)
    assert(vehicleId ~= nil, "required field vehicleId was nil")
    if not filters then filters = {} end
    ---@diagnostic disable-next-line: inject-field
    filters.vehicleId = vehicleId
    ---@diagnostic disable-next-line: param-type-mismatch
    return getPlayerVehiclesInternal(filters)[1]
end

exports('GetPlayerVehicle', getPlayerVehicle)

---@class CreatePlayerVehicleRequest
---@field model string model name
---@field citizenid? string owner of the vehicle
---@field garage? string
---@field props? table ox_lib properties to set. See https://github.com/overextended/ox_lib/blob/master/resource/vehicleProperties/client.lua#L3

---@param request CreatePlayerVehicleRequest
---@return integer? vehicleId, ErrorResult? errorResult
local function createPlayerVehicle(request)
    assert(request.model ~= nil, 'missing required field: model')

    local props = request.props or {}
    if props.plate then
        props.plate = trimPlate(props.plate)
        if doesEntityPlateExist(props.plate) then
            return nil, {
                code = 'duplicate_plate',
                message = 'a vehicle with this plate already exists in the player_vehicles table'
            }
        end
    else
        repeat
            props.plate = trimPlate(qbx.generateRandomPlate())
        until doesEntityPlateExist(props.plate) == false
    end
    props.engineHealth = props.engineHealth or 1000
    props.bodyHealth = props.bodyHealth or 1000
    props.fuelLevel = props.fuelLevel or 100
    props.model = joaat(request.model)

    if not triggerEventHooks('createPlayerVehicle', { citizenid = request.citizenid, garage = request.garage, props = props }) then
        return nil, {
            code = 'hook_cancelled',
            message = 'a createPlayerVehicle event hook cancelled this operation'
        }
    end

    return MySQL.insert.await('INSERT INTO player_vehicles (license, citizenid, vehicle, hash, mods, plate, state, garage) VALUES ((SELECT license FROM players WHERE citizenid = @citizenid), @citizenid, @vehicle, @hash, @mods, @plate, @state, @garage)', {
        citizenid = request.citizenid,
        vehicle = request.model,
        hash = props.model,
        mods = json.encode(props),
        plate = props.plate,
        state = request.garage and State.GARAGED or State.OUT,
        garage = request.garage
    })
end

exports('CreatePlayerVehicle', createPlayerVehicle)

---@param vehicleId integer
---@param citizenid? string
---@return boolean success, ErrorResult? errorResult
local function setPlayerVehicleOwner(vehicleId, citizenid)
    assert(vehicleId ~= nil, "required field vehicleId was nil")
    if not triggerEventHooks('changeVehicleOwner', { vehicleId = vehicleId, newCitizenId = citizenid }) then
        return false, {
            code = 'hook_cancelled',
            message = 'a changeVehicleOwner event hook cancelled this operation'
        }
    end
    MySQL.update.await('UPDATE player_vehicles SET citizenid = @citizenid, license = (SELECT license FROM players WHERE citizenid = @citizenid) WHERE id = @id', {
        citizenid = citizenid,
        id = vehicleId
    })
    return true
end

exports('SetPlayerVehicleOwner', setPlayerVehicleOwner)

---Changes the owner only if the vehicle still belongs to `oldCitizenid`, and is still in `state` if given, once the hooks have run.
---@param vehicleId integer
---@param oldCitizenid string
---@param newCitizenid string
---@param state? State
---@return boolean success, ErrorResult? errorResult
local function transferPlayerVehicle(vehicleId, oldCitizenid, newCitizenid, state)
    assert(vehicleId ~= nil, "required field vehicleId was nil")
    if not triggerEventHooks('changeVehicleOwner', { vehicleId = vehicleId, newCitizenId = newCitizenid }) then
        return false, {
            code = 'hook_cancelled',
            message = 'a changeVehicleOwner event hook cancelled this operation'
        }
    end
    local affectedRows = MySQL.update.await('UPDATE player_vehicles SET citizenid = @newCitizenid, license = (SELECT license FROM players WHERE citizenid = @newCitizenid) WHERE id = @id AND citizenid = @oldCitizenid AND (@state IS NULL OR state = @state)', {
        id = vehicleId,
        oldCitizenid = oldCitizenid,
        newCitizenid = newCitizenid,
        state = state
    })
    if affectedRows ~= 1 then
        return false, {
            code = 'vehicle_changed',
            message = 'the vehicle no longer belongs to the old owner or has another state'
        }
    end
    return true
end

exports('TransferPlayerVehicle', transferPlayerVehicle)

---@param idType 'citizenid'|'license'|'plate'|'vehicleId'
---@param idValue string | number
---@return boolean success, ErrorResult? errorResult
local function deletePlayerVehicles(idType, idValue)
    assert(idType == 'citizenid' or idType == 'license' or idType == 'plate' or idType == 'vehicleId', json.encode(idType) .. ' is not a valid idType')

    local column = idType == 'vehicleId' and 'id' or idType
    MySQL.query.await('DELETE FROM player_vehicles WHERE ' .. column .. ' = ?', {
        idValue
    })
    return true
end

exports('DeletePlayerVehicles', deletePlayerVehicles)

---Find the vehicleId with the given plate if it exists.
---@param plate string
---@return integer? vehicleId
local function getVehicleIdByPlate(plate)
    return MySQL.scalar.await('SELECT id FROM player_vehicles WHERE plate = ?', {
        qbx.string.trim(plate)
    })
end

exports('GetVehicleIdByPlate', getVehicleIdByPlate)

---@class SaveVehicleOptions
---@field vehicleId? integer updates this vehicle instead of looking up the ID of the entity
---@field garage? string
---@field state? State
---@field depotPrice? integer
---@field props? table ox_lib properties table
---@field coords? table vector4

---@param value any
---@return number?
local function toFiniteNumber(value)
    local number = tonumber(value)
    if number and math.abs(number) < math.huge then return number end
end

---@param plate string | number
---@param vehicleId integer
---@return boolean
local function isPlateOfOtherVehicle(plate, vehicleId)
    return MySQL.scalar.await('SELECT 1 FROM player_vehicles WHERE plate = ? AND id <> ? LIMIT 1', {tostring(plate), vehicleId}) ~= nil
end

---@param vehicleId integer
---@param options SaveVehicleOptions
---@return string? query, table? placeholders nil if there is nothing to save
local function buildSaveVehicleQuery(vehicleId, options)
    local crumbs = {}
    local placeholders = {}

    if options.state then
        crumbs[#crumbs+1] = 'state = ?'
        placeholders[#placeholders+1] = options.state
    end

    if options.depotPrice then
        crumbs[#crumbs+1] = 'depotprice = ?'
        placeholders[#placeholders+1] = options.depotPrice
    end

    if options.garage then
        crumbs[#crumbs+1] = 'garage = ?'
        placeholders[#placeholders+1] = options.garage
    end

    if options.props then
        if options.props.plate then
            options.props.plate = trimPlate(options.props.plate)
        end
        -- Applied before the plate on spawn, so another type would make every spawn of the vehicle fail
        if type(options.props.extras) ~= 'table' then
            options.props.extras = nil
        end
        crumbs[#crumbs+1] = 'mods = ?'
        placeholders[#placeholders+1] = json.encode(options.props)

        local plate = options.props.plate
        if (type(plate) == 'string' or type(plate) == 'number') and not isPlateOfOtherVehicle(plate, vehicleId) then
            crumbs[#crumbs+1] = 'plate = ?'
            placeholders[#placeholders+1] = plate
        end

        local fuel = toFiniteNumber(options.props.fuelLevel)
        if fuel then
            crumbs[#crumbs+1] = 'fuel = ?'
            placeholders[#placeholders+1] = fuel
        end

        local engine = toFiniteNumber(options.props.engineHealth)
        if engine then
            crumbs[#crumbs+1] = 'engine = ?'
            placeholders[#placeholders+1] = engine
        end

        local body = toFiniteNumber(options.props.bodyHealth)
        if body then
            crumbs[#crumbs+1] = 'body = ?'
            placeholders[#placeholders+1] = body
        end
    end

    if options.coords and Citizen.Await(coordsColumnExists) then
        crumbs[#crumbs+1] = 'coords = ?'
        placeholders[#placeholders+1] = json.encode(options.coords)
    end

    if #crumbs == 0 then return end

    placeholders[#placeholders+1] = vehicleId

    return string.format('UPDATE player_vehicles SET %s WHERE id = ?', table.concat(crumbs, ',')), placeholders
end

---@param vehicle number entity
---@param options SaveVehicleOptions
---@return boolean success, ErrorResult? errorResult
local function saveVehicle(vehicle, options)
    -- Clients can write this state too
    local vehicleId = options.vehicleId or math.tointeger(Entity(vehicle).state.vehicleid) or getVehicleIdByPlate(GetVehicleNumberPlateText(vehicle))
    if not vehicleId then
        return false, {
            code = 'not_owned',
            message = 'vehicle does not have a vehicleId and plate is not in the player_vehicles table'
        }
    end

    local query, placeholders = buildSaveVehicleQuery(vehicleId, options)
    if not query then
        return false, {
            code = 'nothing_to_save',
            message = 'none of the options can be saved'
        }
    end

    MySQL.update.await(query, placeholders)
    TriggerEvent('qbx_vehicles:server:vehicleSaved', vehicleId)
    return true
end

exports('SaveVehicle', saveVehicle)

---@return boolean
local function hasCoordsColumn()
    return MySQL.single.await("SHOW COLUMNS FROM `player_vehicles` LIKE 'coords'") ~= nil
end

---@return boolean success false if the column is missing and cannot be added
local function addCoordsColumn()
    if hasCoordsColumn() then return true end

    local query = 'ALTER TABLE `player_vehicles` ADD COLUMN `coords` text DEFAULT NULL'
    local _, err = pcall(MySQL.query.await, query)
    if hasCoordsColumn() then return true end

    lib.print.error(('Could not add the column coords to player_vehicles, so vehicle positions are not saved. Run this SQL on your database, then restart the server:\n%s;\n%s'):format(query, err))
    return false
end

MySQL.ready(function()
    local checked, exists = pcall(addCoordsColumn)
    coordsColumnExists:resolve(not checked or exists)
end)

---@return string?
local function getLicenseKey()
    return MySQL.scalar.await([[
        SELECT CONSTRAINT_NAME FROM information_schema.KEY_COLUMN_USAGE
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'player_vehicles' AND COLUMN_NAME = 'license' AND REFERENCED_TABLE_NAME = 'players'
    ]])
end

-- Only tables created before 1.4.2 have this key. With it, deleting one character deletes the vehicles of all characters of the player
MySQL.ready(function()
    local key = getLicenseKey()
    if not key then return end

    local query = ('ALTER TABLE `player_vehicles` DROP FOREIGN KEY `%s`'):format(key)
    local _, err = pcall(MySQL.query.await, query)
    if not getLicenseKey() then return end

    lib.print.error(('Could not remove a key from player_vehicles. Because of it, deleting a character also deletes the vehicles of the other characters of the player. Run this SQL on your database:\n%s;\n%s'):format(query, err))
end)

-- Plates used to be stored with the spaces the game puts in front of short ones
MySQL.ready(function()
    -- Some old tables have no unique key on the plate, so UPDATE IGNORE alone could give two vehicles the same one
    local vehicles = MySQL.query.await([[
        SELECT MIN(spaced.id) AS id FROM player_vehicles spaced
        LEFT JOIN player_vehicles taken ON taken.plate = TRIM(spaced.plate)
        WHERE spaced.plate LIKE ' %' AND taken.id IS NULL
        GROUP BY TRIM(spaced.plate)
    ]])
    for i = 1, #vehicles do
        -- One statement for all of them can deadlock with the vehicle update of qbx_garages at start
        MySQL.update.await('UPDATE IGNORE player_vehicles SET plate = TRIM(plate) WHERE id = ?', {vehicles[i].id})
    end
end)
