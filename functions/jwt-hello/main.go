// Command main is the jwt-hello function: the same plain HTTP server as
// `hello`, duplicated under its own module root because each functions/
// directory is self-contained (a funcrepo function directory IS the
// module root). The JWT trigger around it lives in miura.yaml.
package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
)

func main() {
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, "hello from miura")
	})

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}

	log.Printf("hello listening on :%s", port)
	if err := http.ListenAndServe(":"+port, nil); err != nil {
		log.Fatal(err)
	}
}
