CREATE TABLE `hobola_folder_member` (
	`folderId` text NOT NULL,
	`userId` text NOT NULL,
	PRIMARY KEY(`folderId`, `userId`),
	FOREIGN KEY (`folderId`) REFERENCES `hobola_folder`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`userId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `folder_member_user_idx` ON `hobola_folder_member` (`userId`);--> statement-breakpoint
ALTER TABLE `hobola_folder` ADD `restricted` integer DEFAULT false NOT NULL;--> statement-breakpoint
ALTER TABLE `hobola_share_link` ADD `transcript` integer DEFAULT true NOT NULL;