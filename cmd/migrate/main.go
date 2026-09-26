package main

import (
	"context"
	"flag"
	"log"
	"os"

	"github.com/sifatulrabbi/ios-super-app/internal/migrate"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
)

func main() {
	path := flag.String("db", os.Getenv("DATABASE_PATH"), "SQLite database path")
	flag.Parse()
	if *path == "" {
		log.Fatal("database path is required via -db or DATABASE_PATH")
	}
	db, err := sqlite.Open(*path)
	if err != nil {
		log.Fatal(err)
	}
	defer db.Close()
	if err := migrate.Apply(context.Background(), db.SQL()); err != nil {
		log.Fatal(err)
	}
	log.Print("migrations applied")
}
