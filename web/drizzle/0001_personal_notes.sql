PRAGMA foreign_keys=OFF;--> statement-breakpoint
CREATE TABLE `__new_hobola_note` (
	`id` text PRIMARY KEY NOT NULL,
	`ownerId` text NOT NULL,
	`sourceKey` text NOT NULL,
	`spaceId` text,
	`folderId` text,
	`title` text NOT NULL,
	`body` text NOT NULL,
	`transcript` text NOT NULL,
	`startedAt` integer NOT NULL,
	`endedAt` integer NOT NULL,
	`durationSeconds` integer NOT NULL,
	`publishedAt` integer NOT NULL,
	`updatedAt` integer NOT NULL,
	FOREIGN KEY (`ownerId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action,
	FOREIGN KEY (`spaceId`) REFERENCES `hobola_space`(`id`) ON UPDATE no action ON DELETE set null,
	FOREIGN KEY (`folderId`) REFERENCES `hobola_folder`(`id`) ON UPDATE no action ON DELETE set null
);
--> statement-breakpoint
INSERT INTO `__new_hobola_note`("id", "ownerId", "sourceKey", "spaceId", "folderId", "title", "body", "transcript", "startedAt", "endedAt", "durationSeconds", "publishedAt", "updatedAt") SELECT "id", "ownerId", "sourceKey", "spaceId", "folderId", "title", "body", "transcript", "startedAt", "endedAt", "durationSeconds", "publishedAt", "updatedAt" FROM `hobola_note`;--> statement-breakpoint
DROP TABLE `hobola_note`;--> statement-breakpoint
ALTER TABLE `__new_hobola_note` RENAME TO `hobola_note`;--> statement-breakpoint
PRAGMA foreign_keys=ON;--> statement-breakpoint
CREATE UNIQUE INDEX `note_source_idx` ON `hobola_note` (`ownerId`,`sourceKey`);--> statement-breakpoint
CREATE INDEX `note_space_idx` ON `hobola_note` (`spaceId`,`folderId`);