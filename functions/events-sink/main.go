// Command main is the event-sink function: a miura test function invoked
// via triggers.events (and, on this funcrepo-managed Function, cron
// schedules too). It lives under its own module root because each
// functions/ function directory is self-contained.
package main

import (
	"log"

	"github.com/AidanHilt/PersonalMonorepo/functions/events-sink/internal/eventlog"
)

func main() {
	if err := eventlog.RunServer("event-sink"); err != nil {
		log.Fatal(err)
	}
}
