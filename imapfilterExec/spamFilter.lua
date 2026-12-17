confLoader = require "confLoader"
settings = require "imapfilterSettings"

conftab = confLoader.scandir( settings.configFolder )
print ( "Spam Filter found " ..#conftab .." Config Files!" )

for i, confFile in ipairs( conftab ) do
	print( "Handling config file " ..i );
	local ok, err = pcall( function()
		local config = confLoader.readConf( confFile )
		if config == nil then
			return
		end
		local valid, msg = confLoader.validateConf( config )
		if not valid then
			error( msg )
		end
		valid, msg = confLoader.validateFolders( config )
		if not valid then
			error( msg )
		end
		if ( confLoader.tableHasKey( config, "spamHandling" ) and config.spamHandling ~= "yes" ) then
			return
		end
		local imapObj = IMAP {
			server = config.server,
			username = config.username,
			password = config.password,
			ssl = "ssl3"
		}
		verboseOption = confLoader.getVerboseOption( )
		gmailOption = confLoader.getGmailOption( config )
        batchSize = os.getenv( "FILTER_BATCH_SIZE" )
        maxMailSize = os.getenv( "MAX_MAIL_SIZE" )
		if ( confLoader.tableHasKey( config, "spamSubject" ) ) then
			local spamMessages = imapObj[ config.folders.inbox ]:contain_subject( config.spamSubject )
			imapObj[ config.folders.inbox ]:move_messages( imapObj[ config.folders.spam ], spamMessages )
			if ( spamMessages == nil ) or ( #spamMessages == 0 ) then
				print( "0 spams moved to learn" )		
			end
		end
		local report = "--noreport"
		if ( confLoader.tableHasKey( config, "report" ) and config.report == "yes") then
			report = ""
		end
		if( os.getenv( "DETAILED_LOGGING" ) == "true" ) then
            print( "su -c \"" .. settings.isbgPath
					.. " --imaphost " .. confLoader.escape_for_shell( config.server )
					.. " --imapuser " .. confLoader.escape_for_shell( config.username )
					.. " --partialrun " .. batchSize
					.. " --delete --expunge --spamc --maxsize " .. maxMailSize
					.. " " .. report
					.. " --spaminbox " .. confLoader.escape_for_shell( config.folders.spam )
					.. " --passwdfilename " .. confFile
					.. verboseOption
					.. gmailOption
					.. " \" $USERNAME" )
        end
		confLoader.runChecked( "su -c \"" .. settings.isbgPath
					.. " --imaphost " .. confLoader.escape_for_shell( config.server )
					.. " --imapuser " .. confLoader.escape_for_shell( config.username )
					.. " --partialrun " .. batchSize
					.. " --delete --expunge --spamc --maxsize " .. maxMailSize
					.. " " .. report
					.. " --spaminbox " .. confLoader.escape_for_shell( config.folders.spam )
					.. " --passwdfilename " .. confFile
					.. verboseOption
					.. gmailOption
					.. " \" $USERNAME", "isbg filtering" )
	end )
	if not ok then
		print( "ERROR: Skipping account " .. confFile .. ": " .. tostring( err ) )
	end
end
