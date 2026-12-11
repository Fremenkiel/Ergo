retry policy
error handling
send time based, check when commit
args for con string
clean up memory
tls/SSL
asserts
tests

Clean up wal on eof
wal processor currently block and hold a connection after term is sent.
Add time limit on main test to make them fail and not halt

Research decimal support
Remove buffer lib

w.Write needs SSL handling
Make sure prepareForBind works:
Drop pool
Implement SCRAM-SHA-256-PLUS

Cache table schema and figure out a indicator of the schema having changed, to cut down on reads.
simulated time on all wal stream to speed up timeout
Remove unmanaged hash map
Change PK to take all coumns and save Map(String, String)
Startup params based on env
Reconnect handling on error while sending copy done.

- CH SSL
- Document pgoutput, how to update, what changed.
- Validate config
- config.root tests
- cli help 
- Rethink pg reader and writer

## Tests to do
pg_client
connection manager
