CREATE TABLE `hobola_account` (
	`userId` text(255) NOT NULL,
	`type` text(255) NOT NULL,
	`provider` text(255) NOT NULL,
	`providerAccountId` text(255) NOT NULL,
	`refresh_token` text,
	`access_token` text,
	`expires_at` integer,
	`token_type` text(255),
	`scope` text(255),
	`id_token` text,
	`session_state` text(255),
	PRIMARY KEY(`provider`, `providerAccountId`),
	FOREIGN KEY (`userId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `account_user_id_idx` ON `hobola_account` (`userId`);--> statement-breakpoint
CREATE TABLE `hobola_device` (
	`id` text PRIMARY KEY NOT NULL,
	`userId` text NOT NULL,
	`name` text NOT NULL,
	`tokenHash` text NOT NULL,
	`createdAt` integer NOT NULL,
	`lastUsedAt` integer,
	`revokedAt` integer,
	FOREIGN KEY (`userId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE UNIQUE INDEX `device_token_idx` ON `hobola_device` (`tokenHash`);--> statement-breakpoint
CREATE INDEX `device_user_idx` ON `hobola_device` (`userId`);--> statement-breakpoint
CREATE TABLE `hobola_folder` (
	`id` text PRIMARY KEY NOT NULL,
	`spaceId` text NOT NULL,
	`parentId` text,
	`name` text NOT NULL,
	`createdAt` integer NOT NULL,
	FOREIGN KEY (`spaceId`) REFERENCES `hobola_space`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`parentId`) REFERENCES `hobola_folder`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `folder_space_idx` ON `hobola_folder` (`spaceId`);--> statement-breakpoint
CREATE TABLE `hobola_note_person` (
	`noteId` text NOT NULL,
	`handle` text NOT NULL,
	`label` text NOT NULL,
	`isOwner` integer DEFAULT false NOT NULL,
	`memberId` text,
	`linkedBy` text,
	`linkedAt` integer,
	PRIMARY KEY(`noteId`, `handle`),
	FOREIGN KEY (`noteId`) REFERENCES `hobola_note`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`memberId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `note_person_member_idx` ON `hobola_note_person` (`memberId`);--> statement-breakpoint
CREATE TABLE `hobola_note` (
	`id` text PRIMARY KEY NOT NULL,
	`ownerId` text NOT NULL,
	`sourceKey` text NOT NULL,
	`spaceId` text NOT NULL,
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
	FOREIGN KEY (`spaceId`) REFERENCES `hobola_space`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`folderId`) REFERENCES `hobola_folder`(`id`) ON UPDATE no action ON DELETE set null
);
--> statement-breakpoint
CREATE UNIQUE INDEX `note_source_idx` ON `hobola_note` (`ownerId`,`sourceKey`);--> statement-breakpoint
CREATE INDEX `note_space_idx` ON `hobola_note` (`spaceId`,`folderId`);--> statement-breakpoint
CREATE TABLE `hobola_session` (
	`sessionToken` text(255) PRIMARY KEY NOT NULL,
	`userId` text(255) NOT NULL,
	`expires` integer NOT NULL,
	FOREIGN KEY (`userId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `session_user_id_idx` ON `hobola_session` (`userId`);--> statement-breakpoint
CREATE TABLE `hobola_share_link` (
	`id` text PRIMARY KEY NOT NULL,
	`noteId` text NOT NULL,
	`access` text NOT NULL,
	`createdById` text NOT NULL,
	`createdAt` integer NOT NULL,
	`revokedAt` integer,
	FOREIGN KEY (`noteId`) REFERENCES `hobola_note`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`createdById`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `share_link_note_idx` ON `hobola_share_link` (`noteId`);--> statement-breakpoint
CREATE TABLE `hobola_space_invite` (
	`spaceId` text NOT NULL,
	`email` text NOT NULL,
	`invitedById` text NOT NULL,
	`createdAt` integer NOT NULL,
	PRIMARY KEY(`spaceId`, `email`),
	FOREIGN KEY (`spaceId`) REFERENCES `hobola_space`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`invitedById`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `space_invite_email_idx` ON `hobola_space_invite` (`email`);--> statement-breakpoint
CREATE TABLE `hobola_space_member` (
	`spaceId` text NOT NULL,
	`userId` text NOT NULL,
	`role` text NOT NULL,
	`createdAt` integer NOT NULL,
	PRIMARY KEY(`spaceId`, `userId`),
	FOREIGN KEY (`spaceId`) REFERENCES `hobola_space`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`userId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `space_member_user_idx` ON `hobola_space_member` (`userId`);--> statement-breakpoint
CREATE TABLE `hobola_space` (
	`id` text PRIMARY KEY NOT NULL,
	`name` text NOT NULL,
	`createdById` text NOT NULL,
	`createdAt` integer NOT NULL,
	FOREIGN KEY (`createdById`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE TABLE `hobola_user` (
	`id` text(255) PRIMARY KEY NOT NULL,
	`name` text(255),
	`email` text(255) NOT NULL,
	`emailVerified` integer DEFAULT (unixepoch()),
	`image` text(255)
);
--> statement-breakpoint
CREATE TABLE `hobola_verification_token` (
	`identifier` text(255) NOT NULL,
	`token` text(255) NOT NULL,
	`expires` integer NOT NULL,
	PRIMARY KEY(`identifier`, `token`)
);
