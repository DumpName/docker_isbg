confLoader = require "confLoader"
settings = require "imapfilterSettings"


conftab = confLoader.scandir( settings.configFolder )
print ( "Found " ..#conftab .." Config Files!" )

for i, confFile in ipairs( conftab ) do
	print( "Handling config file " ..i );
	local ok, err = pcall( function( )
		local config = confLoader.readConf( confFile )
		if config == nil then
			return
		end
		local valid, msg = confLoader.validateConf( config )
		if not valid then
			error( msg )
		end
		local imapObj = IMAP {
			server = config.server,
			username = config.username,
			password = config.password,
			ssl = "ssl3"
		}
		mailboxes, folders = imapObj:list_all()
		print( "Mailbox "..config.username.."@"..config.server.." contains:" )
		print( "######MAILBOXES######" )
		for _, m in ipairs( mailboxes) do print( m ) end
		print( "#######FOLDERS#######" )
		for _, f in ipairs( folders) do print( f ) end
	end )
	if not ok then
		print( "ERROR: Skipping account " .. confFile .. ": " .. tostring( err ) )
	end
end
