CREATE TABLE `hobola_connector_token` (
	`hash` text PRIMARY KEY NOT NULL,
	`connectorId` text NOT NULL,
	`kind` text NOT NULL,
	`expiresAt` integer NOT NULL,
	`usedAt` integer,
	FOREIGN KEY (`connectorId`) REFERENCES `hobola_connector`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `connector_token_connector_idx` ON `hobola_connector_token` (`connectorId`);--> statement-breakpoint
CREATE TABLE `hobola_connector` (
	`id` text PRIMARY KEY NOT NULL,
	`userId` text NOT NULL,
	`clientId` text NOT NULL,
	`name` text NOT NULL,
	`createdAt` integer NOT NULL,
	`lastUsedAt` integer,
	`revokedAt` integer,
	FOREIGN KEY (`userId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action,
	FOREIGN KEY (`clientId`) REFERENCES `hobola_oauth_client`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
CREATE INDEX `connector_user_idx` ON `hobola_connector` (`userId`);--> statement-breakpoint
CREATE TABLE `hobola_oauth_client` (
	`id` text PRIMARY KEY NOT NULL,
	`name` text NOT NULL,
	`redirectUris` text NOT NULL,
	`createdAt` integer NOT NULL
);
--> statement-breakpoint
CREATE TABLE `hobola_oauth_code` (
	`codeHash` text PRIMARY KEY NOT NULL,
	`clientId` text NOT NULL,
	`userId` text NOT NULL,
	`redirectUri` text NOT NULL,
	`codeChallenge` text NOT NULL,
	`expiresAt` integer NOT NULL,
	FOREIGN KEY (`clientId`) REFERENCES `hobola_oauth_client`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`userId`) REFERENCES `hobola_user`(`id`) ON UPDATE no action ON DELETE no action
);
--> statement-breakpoint
ALTER TABLE `hobola_device` ADD `agentTools` text;--> statement-breakpoint
ALTER TABLE `hobola_device` ADD `agentToolsAt` integer;