CREATE TABLE `session_v2` (
          `id` text PRIMARY KEY,
          `project_id` text NOT NULL,
          `workspace_id` text,
          `parent_id` text,
          `fork_session_id` text,
          `fork_boundary` text,
          `slug` text NOT NULL,
          `directory` text NOT NULL,
          `path` text,
          `title` text,
          `version` text NOT NULL,
          `share_url` text,
          `summary_additions` integer,
          `summary_deletions` integer,
          `summary_files` integer,
          `summary_diffs` text,
          `metadata` text,
          `cost` real DEFAULT 0 NOT NULL,
          `tokens_input` integer DEFAULT 0 NOT NULL,
          `tokens_output` integer DEFAULT 0 NOT NULL,
          `tokens_reasoning` integer DEFAULT 0 NOT NULL,
          `tokens_cache_read` integer DEFAULT 0 NOT NULL,
          `tokens_cache_write` integer DEFAULT 0 NOT NULL,
          `revert` text,
          `permission` text,
          `agent` text,
          `model` text,
          `time_created` integer NOT NULL,
          `time_updated` integer NOT NULL,
          `time_busy` integer,
          `time_idle` integer,
          `time_viewed` integer,
          `idle_outcome` text,
          `time_compacting` integer,
          `time_archived` integer,
          `time_suspended` integer,
          `resume_attempts` integer DEFAULT 0 NOT NULL,
          CONSTRAINT `fk_session_v2_project_id_project_id_fk` FOREIGN KEY (`project_id`) REFERENCES `project`(`id`) ON DELETE CASCADE
        );
CREATE INDEX `session_v2_project_idx` ON `session_v2` (`project_id`);
CREATE INDEX `session_v2_workspace_idx` ON `session_v2` (`workspace_id`);
CREATE INDEX `session_v2_parent_time_updated_idx` ON `session_v2` (`parent_id`,`time_updated`);
CREATE INDEX `session_v2_time_suspended_idx` ON `session_v2` (`time_suspended`) WHERE "session_v2"."time_suspended" is not null;
CREATE TABLE `session_message` (
          `id` text PRIMARY KEY,
          `session_id` text NOT NULL,
          `type` text NOT NULL,
          `seq` integer NOT NULL,
          `time_created` integer NOT NULL,
          `time_updated` integer NOT NULL,
          `data` text NOT NULL,
          CONSTRAINT `fk_session_message_session_id_session_v2_id_fk` FOREIGN KEY (`session_id`) REFERENCES `session_v2`(`id`) ON DELETE CASCADE
        );
CREATE UNIQUE INDEX `session_message_session_seq_idx` ON `session_message` (`session_id`,`seq`);
CREATE INDEX `session_message_session_type_seq_idx` ON `session_message` (`session_id`,`type`,`seq`);
CREATE INDEX `session_message_session_time_created_id_idx` ON `session_message` (`session_id`,`time_created`,`id`);
CREATE INDEX `session_message_time_created_idx` ON `session_message` (`time_created`);
INSERT INTO session_v2 (id,project_id,slug,directory,title,version,time_created,time_updated,tokens_input,tokens_output,tokens_reasoning,tokens_cache_read) VALUES ('ses_d2ee3f5aeffeqzQy1wKEikZgpJ','a6405ee26df487d6eebc15f928843fff49c99998','sample','/work','HELLO with no tool.','2.5.1',1798804605522,1798804606235,1200,90,60,1800);
INSERT INTO session_message VALUES ('msg_2d11c0a560017Ks9ldW1r0vhpH','ses_d2ee3f5aeffeqzQy1wKEikZgpJ','user',0,1798804605763,1798804605763,'{"time":{"created":1798804605763},"text":"use a tool","files":[]}');
INSERT INTO session_message VALUES ('msg_2d11c0b4e001rapn797Kl4cN34','ses_d2ee3f5aeffeqzQy1wKEikZgpJ','assistant',1,1798804605777,1798804606199,'{"time":{"created":1798804605777,"firstToken":1798804605853,"streamed":1798804605856,"completed":1798804606199},"agent":"build","model":{"id":"fake-model","providerID":"canopy","variant":"default"},"content":[{"type":"tool","id":"call_c7f17fe9824f","name":"shell","executed":false,"state":{"status":"completed","input":{"command":"echo tool-ran > made-by-tool.txt && cat made-by-tool.txt"},"content":[{"type":"text","text":"tool-ran\n"}],"metadata":{"status":"completed","truncated":false,"exit":0}},"time":{"created":1798804605853,"ran":1798804605855,"completed":1798804606136}}],"snapshot":{"start":"4b825dc642cb6eb9a060e54bf8d69288fbee4904","end":"5682855d79542c8b9e17fc7dfe57084207686c79","files":["made-by-tool.txt"]},"finish":"tool-calls","rawFinish":"tool_calls","cost":0,"tokens":{"input":400,"output":30,"reasoning":20,"cache":{"read":600,"write":0}}}');
INSERT INTO session_message VALUES ('msg_2d11c0cfc0016Em8u5o0DgQnbm','ses_d2ee3f5aeffeqzQy1wKEikZgpJ','assistant',2,1798804606206,1798804606235,'{"time":{"created":1798804606206,"firstToken":1798804606220,"streamed":1798804606222,"completed":1798804606235},"agent":"build","model":{"id":"fake-model","providerID":"canopy","variant":"default"},"content":[{"type":"text","text":"ALL DONE after the tool."}],"snapshot":{"start":"5682855d79542c8b9e17fc7dfe57084207686c79","end":"5682855d79542c8b9e17fc7dfe57084207686c79","files":[]},"finish":"stop","rawFinish":"stop","cost":0,"tokens":{"input":400,"output":30,"reasoning":20,"cache":{"read":600,"write":0}}}');
INSERT INTO session_message VALUES ('msg_2d11c0d1d001vDmPQIQRVmh38Q','ses_d2ee3f5aeffeqzQy1wKEikZgpJ','idle',3,1798804606237,1798804606237,'{"time":{"created":1798804606237},"outcome":"succeeded"}');
