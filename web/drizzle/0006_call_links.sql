CREATE TABLE `hobola_share_link_note` (
	`linkId` text NOT NULL,
	`noteId` text NOT NULL,
	`position` integer NOT NULL,
	PRIMARY KEY(`linkId`, `noteId`),
	FOREIGN KEY (`linkId`) REFERENCES `hobola_share_link`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`noteId`) REFERENCES `hobola_note`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `share_link_note_note_idx` ON `hobola_share_link_note` (`noteId`);