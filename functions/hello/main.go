// Command main is the hello function: a plain HTTP server that follows
// the Knative Serving contract (listen on $PORT) and replies to every
// request. Originally the test/functions/cmd/hello fixture; it moved
// here as part of restructuring functions/ into miura's funcrepo layout
// (each function directory is its own module root), and now backs both
// the user-authored `minimal`/`http-jwt` fixtures and the funcrepo-managed
// `hello` Function.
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
