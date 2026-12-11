// Command main is the cron-sink function: a miura test function invoked
// via triggers.schedules. It lives under its own module root because
// each functions/ function directory is self-contained.
package main

import (
	"log"

	"github.com/AidanHilt/PersonalMonorepo/functions/cron-sink/internal/eventlog"
)

func main() {
	if err := eventlog.RunServer("cron-sink"); err != nil {
		log.Fatal(err)
	}
}
