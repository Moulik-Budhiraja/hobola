CREATE TABLE `hobola_recording` (
	`id` text PRIMARY KEY NOT NULL,
	`userId` text NOT NULL,
	`deviceId` text NOT NULL,
	`startedAt` integer NOT NULL,
	`durationSeconds` real NOT NULL,
	`bytes` integer NOT NULL,
	`uploadedAt` integer NOT NULL,
	`claimedAt` integer,
	`claimedBy` text,
	`processedAt` integer,
	FOREIGN KEY (`userId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action,
	FOREIGN KEY (`deviceId`) REFERENCES `hobola_device`(`id`) ON UPDATE no action ON DELETE no action,
	FOREIGN KEY (`claimedBy`) REFERENCES `hobola_device`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `recording_user_idx` ON `hobola_recording` (`userId`,`processedAt`);--> statement-breakpoint
ALTER TABLE `hobola_device` ADD `kind` text DEFAULT 'mac' NOT NULL;--> statement-breakpoint
ALTER TABLE `hobola_device` ADD `home` integer DEFAULT false NOT NULL;