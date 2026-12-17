local json = require "dkjson"

local confLoader = {}

function confLoader.scandir(dirname)
        callit = os.tmpname()
        os.execute("ls -1 "..dirname .. "*.conf >"..callit)
        f = io.open(callit,"r")
        rv = f:read("*all")
        f:close()
        os.remove(callit)

        tabby = {}
        local from  = 1
        local delim_from, delim_to = string.find( rv, "\n", from  )
        while delim_from do
                table.insert( tabby, string.sub( rv, from , delim_from-1 ) )
                from  = delim_to + 1
                delim_from, delim_to = string.find( rv, "\n", from  )
        end
        -- table.insert( tabby, string.sub( rv, from  ) )
        -- Comment out eliminates blank line on end!
        return tabby
end

function confLoader.readConf( filepath )
        local file = assert( io.open( filepath, "rb" ) )
        local content = file:read( "*all" )
        file:close( )
        local jsonConfig = {}
        if content ~= nil then
                jsonConfig = json.decode( content )
                if jsonConfig == nil then
                print("json format error from file:"..filepath)
                end
        end
        return jsonConfig
end

function confLoader.tableHasKey( tab, key )
        return tab[ key ] ~= nil
end

-- Checks the mandatory connection settings from the README (server, username, password). Returns true, or false plus an error message.
function confLoader.validateConf( config )
    if type( config ) ~= "table" then
        return false, "config is not a table"
    end
    local missing = {}
    for _, key in ipairs( { "server", "username", "password" } ) do
        if not confLoader.tableHasKey( config, key )
                or type( config[key] ) ~= "string" or config[key] == "" then
            table.insert( missing, key )
        end
    end
    if #missing > 0 then
        return false, "missing or empty required setting(s): " .. table.concat( missing, ", " )
    end
    return true
end

-- Additionally checks the folder settings. folders.inbox is always required;
-- folders.spam is required only when spam handling is enabled (spamHandling
-- not set or "yes"). Returns true, or false plus an error message.
function confLoader.validateFolders( config )
    local valid, msg = confLoader.validateConf( config )
    if not valid then
        return valid, msg
    end
    if not confLoader.tableHasKey( config, "folders" ) or type( config.folders ) ~= "table" then
        return false, "missing or empty required setting(s): folders"
    end
    local required = { "inbox" }
    if ( not confLoader.tableHasKey( config, "spamHandling" ) ) or config.spamHandling == "yes" then
        table.insert( required, "spam" )
    end
    local missing = {}
    for _, key in ipairs( required ) do
        if not confLoader.tableHasKey( config.folders, key )
                or type( config.folders[key] ) ~= "string" or config.folders[key] == "" then
            table.insert( missing, "folders." .. key )
        end
    end
    if #missing > 0 then
        return false, "missing or empty required setting(s): " .. table.concat( missing, ", " )
    end
    return true
end

function confLoader.getVerboseOption( )
    if( os.getenv( "DETAILED_LOGGING" ) == "true" ) then
        return " --verbose"
    else
        return ""
    end
end

function confLoader.getGmailOption( config )
    if( confLoader.tableHasKey( config, "isGmail" ) and config.isGmail == "yes" ) then
        return " --gmail"
    else
        return ""
    end
end

function confLoader.escape_for_shell( str )
    str = string.gsub( str, "\\", "\\\\" ) -- Ensure backslashes are literal
    str = string.gsub( str, "'", "'\\''" ) -- Handle single quotes within the string
    return "'" .. str .. "'"
end

-- Runs a shell command and raises an error if it exits non-zero.
-- os.execute returns true only when the command exits with code 0 and nil for any non-zero exit, so a nil return means the command failed.
-- Raising lets the caller's pcall report the failure as an account error instead of silently continuing with a broken account.
function confLoader.runChecked( cmd, what )
    if not os.execute( cmd ) then
        error( what .. " failed (non-zero exit; see isbg output above)" )
    end
end

return confLoader
